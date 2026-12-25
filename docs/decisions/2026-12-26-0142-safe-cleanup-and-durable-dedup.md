# 手机安全释放逐批强绑定复核与桌面去重实盘内容核验方案

- 状态：已采纳
- 日期：2026-12-26
- 采纳：已确认采用「持久锚定可信库根 + 每批远端强绑定复核 + 系统交接前终检归属结算（`#2478`）」与「受限句柄分层流式 BLAKE3 + 受限父目录持久发布 + 单一 `TupleAttemptSlot` 所有权收敛（`#2480`）」作为 `0.14.2` 核心数据安全基线落地依据
- 关联：[#2478](https://github.com/hawkeye-xb/P-Pass/issues/2478)、[#2480](https://github.com/hawkeye-xb/P-Pass/issues/2480)

## 一、已拍板边界、源码核验基线与显式合并顺序

本方案对照 `origin/main`（`d2c5080f6ec24d6e58bae4be92106a241491cf2f`，源码基线 `e5dacc7d161b19d3ab34e40d313f6bd8c0662d6a`）逐行核实并收敛，两项能力共同消除同一类结构性风险：**不再把「初次检查的内存旧名单」「文件名存在」「裸路径拼接」或「未验实盘的旧完成回执」当作不可逆删除与跳过重传的依据，而是以持久锚定的可信库根句柄、受限对象实盘证据与单所有权提交门为唯一权威判据**。

### 1. 已拍板产品与安全边界

1. **`#2478` 桌面实盘验真口径**：
   - 保留**「索引 + 限域实盘 `stat`（普通文件且精确字节长度一致）」+ 新增每批远端强绑定复核 + 30 天系统回收站兜底**。
   - 释放空间前**不做全文 BLAKE3 校验**（外置冷盘/大视频库单次纯读与提交前复验耗时过高，闲时后台完整性巡检顺延后续里程碑，不在本次范围内）。
   - **明确外部变化窗口边界**：本方案闭环至「应用把请求交给系统回收站接口」为止；最后一次远端强绑定复核通过后、直至用户在系统确认弹窗点击确认期间，仍存在无法跨端原子锁盘的外部变化窗口。若电脑盘在此时发生外部删除或极罕见的等长原地静默损坏，手机原件仅在系统回收站（「最近删除」）保留期内尚未被清空时可恢复。
2. **`#2480` 零迁移独立先合边界**：
   - `2480-A` 基于现行 **`0018` SQLite schema 零迁移独立先合**，不得读取尚不存在的 `0019` 列，不强依赖未开工的 `#2479`（同步可靠性包）；待 `#2479` 后续合入 `0019` 时，直接沿用本方案建立的单一 `TupleAttemptSlot` 入口扩展持久列。

### 2. 显式合入顺序与 `.github/core-paths.txt` 门禁分级

两张卡共用开库确认的 `TrustedLibraryRoot` 物理根底座，为避免双 PR 各自发明一次性可信根并争抢底座，合入顺序显式固定如下：

1. **前置文档 `PR-0`（`none` / 自动，`Refs #2478`、`Refs #2480`）先行合入 `origin/main`**：冻结本已采纳技术方案，解锁后续 `core` / `core-hidden` 实现 PR。
2. **`2478-A`（`core-hidden` / 人控看不见，`Refs #2478`）先行合入**：交付跨重启持久锚定且已接入真实开库与卸载流程的 `TrustedLibraryRoot`、`RelocationCoordinator`、平台受限相对句柄探针与 `Query` 强绑定能力（`asset.verify_present.bound.v1`），携带命中 `TEST_RE` 的独立测试文件（`crates/daemon/tests/verify_present.rs`）。
3. **`2480-A`（`core-hidden` / 人控看不见，`Closes #2480`）随后合入**：复用 `2478-A` 落地的 `TrustedLibraryRoot` 与受限句柄底座，基于现行 `0018` schema 零迁移独立交付实盘内容核验、受限父目录持久发布、同卷高水位预算与单一 `TupleAttemptSlot` 所有权，携带命中 `TEST_RE` 的独立测试文件（`crates/daemon/tests/flow_delivery.rs`、`crates/core-index/tests/ingest.rs`）。
4. **`2478-B`（Android）与 `2478-C`（iOS）在 `2478-A` 契约冻结后并行实现**：先合入者写 `Refs #2478`，最后一个收口者写 `Closes #2478`。最终 diff 若命中 `.github/core-paths.txt`（如 `DaemonClient.kt` `:69`、`LiveTransport.swift` `:74`、`Core/Proto/**` `:77` 或核心存储文件）则按 `core` 判级，否则按 `ui` 判级并随版本进入验收台账。

| PR 编号 | 关联 Issue | 改动文件范围 | 命中 `.github/core-paths.txt` | `acceptance-gate` 精确分级 | 合入顺序与前置依赖 |
| --- | --- | --- | --- | --- | --- |
| **PR-0** | `Refs #2478`、`Refs #2480` | `docs/decisions/2026-12-26-0142-safe-cleanup-and-durable-dedup.md` | 无 | **`none`（自动）** | 最先合入 `origin/main` |
| **2478-A** | `Refs #2478` | `crates/platform/src/{lib,windows}.rs`、`crates/proto/src/msgs.rs`、`crates/daemon/src/{main,layout,ipc,relocate,router,query}.rs`、`crates/daemon/tests/verify_present.rs` | `crates/proto/**`（`:39`）、`crates/platform/src/windows.rs`（`:83`）、`crates/daemon/src/relocate.rs`（`:92`） | **`core-hidden`（人控看不见）** | 依赖 `PR-0`；**先于 `2480-A` 交付 `TrustedLibraryRoot` 底座** |
| **2480-A** | `Closes #2480` | `crates/platform/src/{lib,windows}.rs`、`crates/core-index/src/{confine,ingest}.rs`、`crates/daemon/src/{main,flow_delivery,residue}.rs`、`crates/storage/src/{flow_delivery_repo,source_repo}.rs`、`crates/daemon/tests/flow_delivery.rs`、`crates/core-index/tests/ingest.rs` | `crates/platform/src/windows.rs`（`:83`）、`crates/storage/**`（`:89`）、`crates/core-index/**`（`:90`） | **`core-hidden`（人控看不见）** | 依赖 `PR-0` 与 `2478-A` 底座；基于 `0018` 零迁移独立合入 |
| **2478-B** | 先合 `Refs #2478` / 末棒 `Closes #2478` | `apps/android/.../MainActivity.kt`、`proto/Proto.kt`、`transport/VerifyPresentClient.kt`、`backup/cleanup/{CleanupService,CleanupMediaSource,CleanupController,DeviceRemovalController,SafeCleanupExecutor,CleanupTrash,CleanupVerifier}.kt`、`ui/{CleanupScreen,DeviceRemovalDialogs}.kt` 及单测 | 触及 `DaemonClient.kt`（`:69`）或 `backup/order/**`（`:94`）则升 `core`，否则无 | **`ui`（盯梢）**（按最终 diff 判级） | 依赖 `2478-A` 协议冻结；与 `2478-C` 并行 |
| **2478-C** | 先合 `Refs #2478` / 末棒 `Closes #2478` | `apps/ios/Packages/PPassCore/Sources/PPassCore/Cleanup/{SafeCleanupWire,SafeCleanupExecutor}.swift`、`apps/ios/PPass/Live/LiveSafeCleanupService.swift`、释放确认界面及 `PPassCoreTests` / `PPassTests` | 触及 `LiveTransport.swift`（`:74`）、`Proto/**`（`:77`）或 `OrderStore.swift`（`:97`）则升 `core`，否则无 | **`ui`（盯梢）**（按最终 diff 判级） | 依赖 `2478-A` 协议冻结；与 `2478-B` 并行 |

---

## 二、`#2478` 手机安全释放空间逐批强绑定复核（P0）

### 1. 背景与源码根因证据

1. **执行阶段沿用初验旧名单，未逐批复核且服务端无强绑定**：
   - 手机端仅在用户点击「释放空间」入口调一次 `asset.verify_present`。进入部分缺失二次确认页（`CleanupController.kt:228, 245`、`DeviceRemovalController.kt:215-261`、`LiveSafeCleanupService.swift:851`）或分批系统回收站循环（Android `CleanupTrash.kt:79-155`、iOS `SafeCleanupExecutor.swift:245, 261-315`）后，直接复用初验内存名单，不再向电脑复核。
   - 服务端 `crates/daemon/src/router.rs:761, 881-894` 与 `crates/daemon/src/query.rs:846-952, 1072-1090` 既未绑定配对代次、库身份、进程实例与挪库代次，又在 `query.rs:914-952` 通过裸路径二次解析 `metadata`，无法防范请求前或请求中途换卷、换上级目录或挪库交错。
2. **仅凭逻辑库标记无法防范跨重启换入同标记副本盘**：
   - `crates/daemon/src/main.rs:422-448, 482-505, 1320-1336`、`crates/daemon/src/layout.rs:97-108, 154-155, 190-192` 与 `crates/daemon/src/ipc.rs:1008-1015` 仅凭本机配置路径与 `.ppf/library-id`（32 个十六进制字符，见 `layout.rs:28-35`）校验开库与重检。若在 `daemon` 停机时换挂带相同 `.ppf/library-id` 拷贝的副本盘再重启，单靠进程内会话句柄仍会把副本盘当成可信根并允许新建计划放行释放。
3. **Android 页面级注册与跨重建生命周期脱节**：
   - `apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanupScreen.kt:145-156` 与 `DeviceRemovalDialogs.kt:106-116` 使用 Composable 级 `rememberLauncherForActivityResult`，离页即销毁；复用同一注册键时无法区分超时后迟到的旧批次 A `RESULT_OK` 与新批次 B；若仅将注册键绑定到单个 `MainActivity` 实例（`MainActivity.kt:154-164`），配置变更导致 `Activity` 重建时仍会丢失在途弹窗的真实结果。
4. **持久预登记顺序与本机版本可变窗口**：
   - Android `CleanupService.kt:193-212` 按 URI 构造回收站请求，iOS `LiveSafeCleanupService.swift:137-155, 176-185` 先异步遍历 `matchesExpectedVersion` 再调 `performChanges`。若先做本机版本终检再写持久预登记，或写完预登记不再对本机版本与时效做零新增持久 I/O 的最后同步校验，则持久写阻塞期间手机同一媒体 ID 被原地编辑或远端证据超龄时，仍会把已变动原件送进系统回收站。

### 2. 验收不变量（`INV-2478-1`..`INV-2478-4`）

- **`INV-2478-1`（候选缩减单调性）**：允许送交系统回收站的集合，只能是「本次初验向用户展示过的原始候选、原始本机版本、且 Live Photo 主图 `primaryHash` 与伴随视频 `companionHash` 双件同时在场」的真子集；二次确认与批次推进期间严禁混入新候选。
- **`INV-2478-2`（跨重启持久可信根锚定、每批强绑定复核与无新增持久 I/O 的交接同步终检）**：桌面 `Query` 必须锚定与本机索引关联持久化的可信根物理身份，通过同一已限域根句柄完成标记核对与逐级不跟随 `stat` 探测，并在单次 RPC 首尾复核当前挂载、配对与统一挪库代次；手机每批提交前必须串行向电脑重验该批全部必需哈希（`verified ∩ missing == ∅` 且全部显式命中 `verified`）、匹配同一 `VerifyBinding`，并在完成异步初筛与**先持久写入 `SUBMITTED_UNKNOWN` 预登记**之后、于调起系统删除接口的同一同步交接点完成**零新增持久 I/O** 的最终本机版本/变更令牌、权限、取消、实时 `pairingId` 与 `oldestEvidenceAtMs` 时效终检（任一项不满足即仅清本批预登记并中止，系统提交次数 = `0`）。
- **`INV-2478-3`（能力缺失 Fail-Closed 与统一可信探测路径）**：新手机检测到电脑 `hello.capabilities` 缺少 `asset.verify_present.bound.v1` 时必须直接禁用释放并提示升级电脑端；新桌面无论请求是否携带 `expected_binding`，均走同一条可信根探测路径并回填 `binding`，严禁凭 `expected_binding == None` 猜测旧版或降级绕过可信根核验。
- **`INV-2478-4`（跨页面与重建隔离的归属确认落账）**：Android 必须将批次身份与接收/丢弃状态与 `Activity` 实例彻底解耦，每批分配未排空前绝不复用的独立真实注册键 `"ppass_trash_$batchAttemptId"`，并在配置变更重建时恢复重挂或显式终结丢弃迟到回调（两路均严禁重发系统删除、旧回调严禁清除新批预登记）；双端**唯独**收到确属本批系统确认结果并先持久翻为 `SYSTEM_CONFIRMED` 后才幂等落账，分离 `systemDeletedCount` 与 `ledgerCommitFailed`，无归属缺席（`PHAsset` 消失或 `IS_TRASHED`）绝不补成本批成功。

### 3. 详细技术设计

#### （1）协议与无状态四元组 `VerifyBinding`（`2478-A`）

1. **`crates/proto/src/msgs.rs`（`:848-870, :1090-1102`）与 `crates/daemon/src/router.rs`（`:33-43, :479, :535-542, :761, :836, :881-894`）**：
   - 在 `pub mod capabilities` 新增常量 `ASSET_VERIFY_PRESENT_BOUND_V1 = "asset.verify_present.bound.v1"`，加入 `SERVER_CAPABILITIES`。
   - 复用 `asset.verify_present`，扩展请求与响应结构体（附加字段均带 `#[serde(default, skip_serializing_if = "Option::is_none")]`）：
     ```rust
     #[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
     pub struct VerifyBinding {
         pub pairing_id: String,
         /// 32 个十六进制字符，与 `.ppf/library-id` 及 `layout.rs:28-35` 一致。
         pub library_id: String,
         /// 进程生命周期唯一的 128-bit 随机标识（32 个十六进制字符，纯内存）。
         pub daemon_instance_id: String,
         /// BLAKE3 keyed digest of (daemon_instance_id, canonical_library_root, root_and_marker_physical_id, relocate_epoch)；绝不外发原始路径。
         pub root_fingerprint: String,
     }

     #[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
     #[serde(default)]
     pub struct AssetVerifyPresentRequest {
         pub hashes: Vec<String>,
         #[serde(skip_serializing_if = "Option::is_none")]
         pub expected_binding: Option<VerifyBinding>,
     }

     #[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
     #[serde(default)]
     pub struct AssetVerifyPresentReply {
         pub verified: Vec<String>,
         pub missing: Vec<String>,
         #[serde(skip_serializing_if = "Option::is_none")]
         pub binding: Option<VerifyBinding>,
     }
     ```
   - **严禁跨 RPC 绑定 QUIC 连接 ID**：`crates/transport/src/mobile_ffi.rs:1016-1019, 1451-1474` 中 Android 与 iOS 共用的 `CtrlClient::call_inner` 为逐请求新建短连接（`connect_dedicated` + `CloseConn`）。因此 `router.rs:479` `serve_stream` 仅将本次经 TLS 认证的 `(peer, auth_pairing_id)` 经 `dispatch` → `handle_query` 透传给 `query.verify_present`。
   - **省略 `expected_binding` 的统一探测语义**：无论是新手机初验首块还是老手机 v1 请求，只要请求省略 `expected_binding`，新桌面**一律经同一可信根探测路径执行核验并在响应中填充 `binding`**（老手机忽略 JSON 附加字段，服务端严禁凭 `None` 猜测旧版或走弱校验分支）。
   - **四象限兼容矩阵**：

| 手机端 \ 桌面端 | 新桌面（声明 `asset.verify_present.bound.v1`） | 旧桌面（缺少 `asset.verify_present.bound.v1`） |
| --- | --- | --- |
| **新手机** | 完整强绑定逐批复核；初验首块固化 `planBinding`，后续所有分块与每批提交前携带 `expected_binding = planBinding` 并严格校验一致 | 检测到缺少 `bound.v1` 能力，**Fail-Closed 禁用释放**（Android `CAPABILITY_MISSING` / iOS `desktopLacksCapability`），提示升级电脑端 |
| **旧手机** | 省略 `expected_binding`，新桌面仍走同一可信根探针并返回含 `binding` 的响应；旧手机忽略附加字段按 v1 兼容运行（列入兼容说明） | 基线遗留行为 |

#### （2）跨重启持久可信根锚点、`RelocationCoordinator` 与有界卸载（`2478-A`）

1. **跨重启持久可信根锚点（对照 `main.rs:422-448, 482-505, 1320-1336`、`layout.rs:97-108, 154-155, 190-192`、`ipc.rs:1008-1015`）**：
   - 将受管库已确认的**物理根身份**（库根目录与 `.ppf/library-id` 的平台物理标识 `(dev, ino)` / `(vol_serial, file_id)`，或等价不可由单纯文件拷贝伪造的可信锚点）与本机索引（`<local_base>/libraries/<library_id>/`）关联持久化存储。
   - **开库校验门**：启动开库时，以不跟随方式打开库根句柄 `PinnedLibraryRoot`，**通过同一已限域句柄**读取 `.ppf/library-id`（验证为 32 个十六进制字符且等于本机记录 `library_id`）并采集物理身份，与本机持久化可信锚点逐项比对；**逻辑标记与物理身份全部匹配后**，才向 `Query` 启用该 `TrustedLibraryRoot` 的释放验真能力。
   - **既有库迁移与设备号变动的保守拒绝**：对于升级前尚无持久物理锚点记录的既有库，或外置盘/文件系统重挂导致设备号变动且无法自动再确认的库，**对空间释放能力采取 fail-closed 保守拒绝**，直至用户通过受控选库（`config.set_library`）或受控搬迁完成（`relocate::complete`）显式重新确认并更新持久锚点。**严禁把进程普通重启或 `library.recheck`（`ipc.rs:1008-1015`）当作重新授权来静默覆写持久锚点**。
   - **fail-closed 增强判据说明**：物理身份是有意设计的 fail-closed 安全增强判据，不承诺跨外置盘卸载重挂后操作系统保持原设备号；重挂变号时安全拒绝并要求受控重验，零数据损失。
2. **会话内根句柄持有与有界卸载流程（`main.rs:972-991`）**：
   - 会话运行期间 `TrustedLibraryRoot` 持有已限域打开的库根句柄供 `Query` 与后续 `#2480` 复用；
   - 当进程退出或批准正常卸载卷（`crates/daemon/src/main.rs:972-991`）时，必须先将 `TrustedLibraryRoot` 标记失效（阻断新探针进入）、通知并等待在途读盘/探测用方有界停止，再**主动释放持有的根目录句柄**，避免打开的目录描述符卡住系统安全弹出外置盘。
3. **统一挪库协调器与单次 RPC 首尾对账（`ipc.rs:595`、`relocate.rs:60-77, 314-325, 862-871`、`query.rs:846-952, 1072-1090`）**：
   - 在 `relocate.rs` 建立 `RelocationCoordinator`（进程内一致锁 + 单调 `RELOCATE_EPOCH: AtomicU64` + 磁盘 `plan_path` 检查）：`ipc.rs:595` → `relocate::plan`（`:314-325`）在写计划文件前先置活跃屏障并递增 `RELOCATE_EPOCH`，`relocate::complete` / 放弃清理（`:862-871`）清完计划后再递增 `RELOCATE_EPOCH`。`relocation_guard_state(local_base)` **唯独在无活跃搬迁且 `plan_path` 明确返回 `ErrorKind::NotFound` 时返回 `Idle { epoch }`**，任何读错、权限错或解析错一律返回 `BlockedOrUnknown` 拒绝验真。
   - 单次 `query.verify_present` 执行严格三段式：
     1. **Head**：读取已启用的 `trusted = self.trusted_root.snapshot()`（未启用或已失效直接返 `LibraryUnavailable`）；通过 `trusted.pinned_root` 核对 `.ppf/library-id`；从当前挂载路径 `self.library_root` 不跟随打开并验证当前挂载仍解析到 `trusted` 同一物理身份；核验 `relocation_guard_state == Idle { epoch }` 与 `db.active_pairing(&peer.0) == Some(auth_pairing_id)`；组装 `head: VerifyBinding`，若请求携带了 `expected_binding` 且不等于 `head` 则立即拒绝。
     2. **Probe**：全部候选（上限 `200`）全程相对 `trusted.pinned_root` 逐级不跟随软链/reparse point 解析并 `fstat` 目标普通文件，验证同卷且 `len == expected > 0`；仅主路径明确 `NotFound` 时才顺查合法 `asset_source`，`PermissionDenied` 或越界链接不得靠别名翻案。
     3. **Tail**：全部探针结束后，再次从当前挂载路径不跟随复核其仍指向同一个 `trusted` 物理根与标记身份、`db.active_pairing` 未变且 `relocation_guard_state` 仍为同一 `Idle { epoch }`；任一变化或读错则整批作废拒绝。

#### （3）Android 跨页面与 Activity 重建所有权（`2478-B`）

1. **彻底移除页面级注册**：删除 `ui/CleanupScreen.kt:145-156` 与 `ui/DeviceRemovalDialogs.kt:106-116` 中的 `rememberLauncherForActivityResult`。
2. **进程级协调器与 `MainActivity` 宿主解耦（`MainActivity.kt:154-164`）**：
   - 由进程级 `TrashLaunchCoordinator` 持有批次身份、待结算状态与每个在途批次的接收/丢弃策略，生命周期完全独立于 `Activity` 实例。
   - **独立真实注册键**：每次拉起系统 `createTrashRequest` 前分配全局唯一注册键 `"ppass_trash_$batchAttemptId"`，通过 `activityResultRegistry.register(regKey, StartIntentSenderForResult(), callback)` 独立向系统注册，**未排空前绝不复用**；同一时刻最多 1 个活跃等待批次。若批次 A 等待超时结束 UI 等待，仅将 A 标为 `TIMED_OUT_DRAINING` 并保留 `regKey_A` 的丢弃隔离绑定，新批次 B 使用全新的 `regKey_B = "ppass_trash_${B.batchAttemptId}"`，确保 A 迟到的 `RESULT_OK` 绝不会结算到 B 的清单。
   - **配置变更 `Activity` 重建收口**：新 `MainActivity` 在 `onCreate` 恢复现有 `activityResultRegistry` 后，必须对进程协调器中尚未排空的旧在途键按以下两种明确策略之一处理：
     - **策略 1（同进程重挂恢复归属）**：在 `onCreate` 按原键 `"ppass_trash_$batchAttemptId"` 重新注册并绑定对应批次处理器，系统弹窗返回时按原键准确完成归属结算；
     - **策略 2（显式终结未知并保留丢弃键）**：明确将该批终结为未知、释放协调器等待锁，同时仍以原键 `"ppass_trash_$batchAttemptId"` 注册**仅用于丢弃迟到结果并注销该键**的空处理者。
     - **共同铁律**：无论走哪一路，**严禁重发系统删除请求**，且旧键迟到回调**严禁清除或修改任何新批次的预登记记录**；进程冷启动后若缺乏确凿系统归属，继续按 `UNKNOWN` 计 `0` 成功。
   - 离页 `cancelWork()` 仅取消尚未拉起的后续批次，不影响已在途弹窗的宿主结果接收。

#### （4）双端统一 5 步提交顺序与零新增持久 I/O 同步终检（`2478-B` / `2478-C`）

Android（`CleanupService.kt:63-86, 193-212`、`CleanupTrash.kt:79-155`、`VerifyPresentClient.kt`）与 iOS（`SafeCleanupWire.swift`、`SafeCleanupExecutor.swift:261-315`、`LiveSafeCleanupService.swift:130-185`）对每个批次严格执行同一 5 步顺序（若持久单槽尚存未落完账的 `SYSTEM_CONFIRMED`，先幂等补账再启新批；Android 同步移除 `CleanupService.kt:63-67` 的 `by lazy` 死缓存地址）：

1. **每批远端强绑定复核**：提取该批全部必需哈希（Live Photo 必含 `primaryHash + companionHash`），在首块发出前记录单调时钟 `oldestEvidenceAtMs`，按 `200`/批串行调用 `asset.verify_present(hashes, expected_binding = planBinding)`；强制校验 `reply.binding == planBinding`、`verified ∩ missing == ∅` 且全部必需哈希显式在 `verified` 中。
2. **本机异步初筛与请求构造**：Android 完成初筛并构造 `createTrashRequest`；iOS 完成 `fetchAssetsById` 与异步 `matchesExpectedVersion`（`LiveSafeCleanupService.swift:137-155`）确定精确 `submittedIds`。
3. **先持久写入 `SUBMITTED_UNKNOWN` 预登记**：将 `(phase = SUBMITTED_UNKNOWN, batchAttemptId, regKey, pairingId, submittedItems)` 原子持久落盘，把磁盘写延迟完整纳入后续时效门。
4. **交接点零新增持久 I/O 同步终检并调用系统删除**：在真正调用 Android `perAttemptLauncher.launch(request)` 或 iOS `PHPhotoLibrary.shared().performChanges`（`LiveSafeCleanupService.swift:151-157, 176-185`）的同一交接点，**不插入任何新的持久 I/O**，同步核对：
   - 本批精确清单的**本机媒体版本 / 可证明捕获同批版本的变更令牌与读写权限**仍与初验一致（封死持久写阻塞期间同一媒体 ID 被原地编辑的窗口）；
   - `!cancelled` 且实时 `pairingId == planBinding.pairingId`；
   - `now - oldestEvidenceAtMs <= MAX_EVIDENCE_AGE_MS`。
   - **任一项失配、超龄或系统启动同步抛错**：**仅清理本 `batchAttemptId` 刚写下的 `SUBMITTED_UNKNOWN` 预登记**（并注销未发出的 `regKey`）立即中止，系统提交次数 = `0`。若仅属证据超龄且未超过 `MAX_REVERIFY_RETRIES_PER_BATCH = 2`，允许折半缩批重验；若属本机版本变动，只能中止或严格按原始允许集合剔除变动项后重做较小批次。
5. **系统归属确认 → 先翻 `SYSTEM_CONFIRMED` → 幂等落账**：唯独收到确属本批独立注册键/回调的系统确认（iOS `performChanges` 成功回调本批 `submittedIds`；Android 专属 `regKey` 收到 `RESULT_OK` 并经不过滤 `IS_TRASHED` 的探针核实已进回收站子集），先原子持久翻为 `SYSTEM_CONFIRMED`，再按精确版本幂等写入 `OrderStore` 并清槽。显式分离 `systemDeletedCount` 与 `ledgerCommitFailed`（写账失败保留 `SYSTEM_CONFIRMED` 重试）；若进程死在系统返回与持久记 `SYSTEM_CONFIRMED` 之前，重启见 `SUBMITTED_UNKNOWN` 一律清槽计 `0` 成功、不重发系统删除、交普通 `sourceMissing` 对账，**无归属缺席（`PHAsset` 消失或 `IS_TRASHED`）绝不补成本批成功**。

### 4. 测试与反证映射（红 → 绿 → 撤销回红）

| 用例编号 | 覆盖不变量与核心反证场景 | 红 → 绿 → 撤销回红闭环判据 |
| --- | --- | --- |
| `TC-CORE-048` | **`daemon` 停机时换入带相同 `.ppf/library-id` 副本盘再重启后新建计划必拒，换回原盘可恢复**；首次请求前与单次探测中途换盘又换回不混卷；二次确认停留期删图/拔盘/解绑重配；原可信卷正常在场放行正例 | 副本盘与各类中途变动系统提交均为 `0`，原可信卷正常核验放行且卸载释放根句柄不阻塞 → 撤掉持久物理锚点、改为每次 RPC 现开路径或退回裸路径 `metadata` 即回红 |
| `TC-CORE-049` / `TC-SOAK-011` | **`MainActivity` 配置变更重建后旧弹窗结果到达且随后另一批次正常完成**（账本准确且不重发删除）；同页 A 超时 → B 启动 → A 迟到 `RESULT_OK` 隔离；离页销毁 Composable 回调收尾；**预登记写入未超龄但手机同一媒体 ID 已换版本（系统调用 = `0`）**；**持久写耗尽证据时效（系统调用 = `0` 且清理本批预登记）**；`SUBMITTED_UNKNOWN` 崩溃遇外部删图计 `0` 成功 vs `SYSTEM_CONFIRMED` 幂等补账 | 全部越界/竞态场景系统误删 = `0`、旧回执绝不串批或清新批预登记、重建与离页后账本精确结算 → 退回页面级单 launcher、去掉重建键恢复/丢弃、取消预登记后版本终检或把预登记挪到终检之后即回红 |
| `TC-CORE-050` | `stat` 契约下 Live Photo 伴随视频缺失/截断/0 字节/目录/越界软链/权限拒绝整组 `0` 提交；仅主路径明确 `NotFound` 可查合法 `asset_source` | 撤掉伴随件双哈希核验或允许 `PermissionDenied` 靠别名翻案即回红 |
| `TC-CORE-051` | **`0/199/200/201` 批界**；**四象限兼容矩阵**（含新桌面为省略 `expected_binding` 的请求经同一可信路径填充 `binding`、新手机遇旧桌面缺 `bound.v1` 禁用释放）；**`daemon` 停机换副本盘重启拒放 + 换回恢复**；`library.recheck` 不把错盘重授权；挪库计划发布/清除与单 RPC 尾部复核交错；`relocation-plan` 不可读；Viewer `RoleForbidden`；未配对 `NotPaired` | 撤掉持久根锚定、`RelocationCoordinator`、尾部复核、`bound.v1` 检查或 200 上限即回红 |
| `TC-CORE-052` | 等长 1 字节篡改（按已拍板 `stat` 口径标注为已知边界，系统回收站仅在尚保有原件时兜底） | 明确边界断言，严禁将 `stat` 测试伪命名为「全文内容已校验」 |
| `TC-CORE-053` / `TC-CORE-054`（E3） | Android API 29 禁用、外部文件夹素材永不入候选；真机区分外部删除与本批清理、30 天回收站找回与存回零循环重传 | 撤掉 API 门、来源过滤或归属证据守卫即回红 |

---

## 三、`#2480` 桌面副本实盘判据、安全补写与已完成重绑收敛（P1）

### 1. 背景与源码根因证据

1. **四条关键路径将「索引有行 + `Path::exists()`」误判为磁盘已有完好正本**：
   - `crates/core-index/src/ingest.rs:154-166` `has_durable_copy` 与 `:232-270` `record_duplicate_source_with_pair` 仅检 `.exists()`；
   - `crates/daemon/src/flow_delivery.rs:1056-1102` `rebind_completed_flow_grant`（`NET-22`）未验磁盘即重绑并签发 `completed` 假回执；
   - `crates/storage/src/flow_delivery_repo.rs:334-415` 在事务外验盘且未校验对象物理身份、未区分直接命中与 `asset_alias`；
   - `crates/core-index/src/ingest.rs:525-600, 882-916, 1155-1217` 入库算完新文件哈希后仍用 `.exists()` 判重，原路径被 0 字节、等长坏件或目录占位时反而删除 `staging` 好文件（`flow_delivery.rs:1534`），且目录创建、硬链、落盘与清理均用裸路径字符串，亦未在 `ingest` 前置比对 `expected_hash`。
2. **文件发布耐久性与复制回退高水位缺口**：
   - 若先按可变暂存名硬链至正式文件名再查身份，名称被替换会先发布错误对象且无法收回；复制分支若不在写方退出后对完整隐藏件 `fsync`、相对受限父目录 `no-replace` 发布并随后 `fsync` 最终父目录与新建目录链，崩溃后会出现已签回执但正式目录项丢失；
   - 基线容量准入 `crates/daemon/src/flow_delivery.rs:895-930` 第二项 `size` 已分给 `blobs.rs:1035-1051` 的导出落盘（Flow 同时保留 blob），复制回退在同卷额外产生一份完整复制件，且并发请求各自查空闲空间会双算可用容量。
3. **跨等待所有权漂移、完成布尔缓存失效与 `0018` 旧手机恢复契约缺口**：
   - `flow_delivery_repo.rs:128-148` `upsert_flow_grant_at` 带 `WHERE state != 'completed'`，不能跳过 `rebind`；若另建旁路待验表或在等待 `suspend`/取消退出后不复核 `owner_gen` 与预约，B 刚接管内存时慢 A 或迟到 `suspend` 会破坏 B；普通 Flow 文件发布早于 SQLite 回执事务（`flow_delivery.rs:1496-1553`），裁决若晚于发布则取消仍会漏写盘；
   - 进程内若缓存 `verified_completed_tuples` 跳过后续复查，先验真成功、后磁盘遭等长外部改坏再查 `status` 会重放假回执；
   - `crates/proto/src/msgs.rs:514-519, 713-724` 中 `FlowFetchRequest` 必须含 `provider`，不能装载无票据的 `status` 验盘；且生产旧端 iOS `DeliveryClassification.swift:105-112, 158-165` 与 Android `NativeFlowDeliveryPort.kt:279-284, 751-756` 会将 `not_found` 判为 `InconsistentReply / ItemFailure` 扣减单件失败预算，对 `active` 则仅轮询（`DeliveryPort.swift:505-516`、`NativeFlowDeliveryPort.kt:602-618`）不会主动 re-offer。

### 2. 验收不变量（`INV-2480-1`..`INV-2480-4`）

- **`INV-2480-1`（受限持句柄核验至提交门、前置期望哈希校验与禁止完成布尔缓存）**：所有跳过网络拉取或重放 `completed` 回执的路径，必须相对 `TrustedLibraryRoot` 逐级不跟随打开普通文件，在同一持续持有的 `held_file: File` 上完成 `len == asset.bytes > 0` 与流式 BLAKE3 校验，并持句柄直至同 `hash` `AssetCoordGate` 与 `BEGIN IMMEDIATE` 提交门复核物理身份；**严禁以进程内完成布尔集合跳过后续回放核验**（同一进行中的核验任务可合并共享，不得跳过失效检查）；Flow 入库前置接收 `expected_hash`，在任何目录创建、临时件写入、文件发布或数据库读写之前校验 `staged` 实算哈希，失配即零副作用中止。
- **`INV-2480-2`（统一 `16 MiB` 分层预算与同卷复制高水位预留）**：新 `offer`、已完成重绑与无票据 `status` 统一以 `INLINE_DURABLE_VERIFY_MAX_BYTES = 16 MiB` 为内联上限，采用有界并发 `Semaphore(4)` 非阻塞 `try_acquire_owned()`（满额即转后台，绝不在控制面排队等待），后台每 `256 KiB` 块间检 `CancellationToken`；进入复制回退分支时按实际卷分别预算，同卷须覆盖 `剩余 blob 写量 + 完整导出 + 完整复制 + 256 MiB 保留量` 并以同卷预留/有界协调防止并发双算，容量不足安全退出仅回收本次物料，稳态严格保持 1x（`du -sh` 验收）。
- **`INV-2480-3`（已证明对象硬链、严格持久发布顺序与坏占位零破坏）**：原 `rel_path` 被坏文件或目录占据时一字不动，完整保留既有按来源设备分目录及 Live Photo 伴随件对齐放置规则（`ingest.rs:882-895`）；仅当能直接绑定已验文件对象（相对句柄 `linkat` 并立即核实同物理身份 `(dev, ino)`）时才允许硬链，否则在写方彻底退出后从服务控制的同卷暂存对象复制到受限目标父目录 `ConfinedDirHandle` 下的本尝试专属隐藏临时件（必要时发布前复核预期哈希），严禁检查后再按可变名称改名或 `unlink`；严格按 **`fsync(file)` → 相对 `ConfinedDirHandle` 原子 `no-replace` 发布 → `fsync` 最终父目录及本次新建目录链 → 成功后写索引与可重放回执** 顺序执行，且清理仅按受限句柄 + 物理身份删除本尝试拥有对象。
- **`INV-2480-4`（`0018` 零迁移单槽全权、等待后复核、发布前裁决与旧端无损恢复契约）**：单一 per-tuple `TupleAttemptSlot` 统一掌管所有权（无第二套旁路表）；每条跨等待操作重取锁应用前必须复核捕获的 `owner_gen` 与预约仍当前；最终内存-数据库裁决必须发生在第一处不可逆文件发布之前（慢速读写与等待严禁留在叶子锁内）；分离「仅验盘」与「持新 `provider` 票据 `offer`」的数据结构；已证坏件且无新票据的 `completed` 元组**严禁返回 `not_found`**，改返旧端已识别为无损路径重试的 `cancelled`（同时保留真未知元组的 `not_found`、保留历史完成行直至明确 `offer` 通过 CAS 重开，并严格区分崩溃遗留 durable `active` 续拉）。

### 3. 详细技术设计（`2480-A`，基于现行 `0018` 零迁移独立先合）

#### （1）分层流式 BLAKE3、持句柄至提交门与入库前置哈希校验

1. **受限句柄核验与分层并发（`crates/platform/src/{lib,windows}.rs`、`crates/core-index/src/{confine,ingest}.rs`）**：
   - 复用 `2478-A` 落地的 `TrustedLibraryRoot` / `PinnedLibraryRoot::open_confined_regular_file`，逐级不跟随软链/reparse point 打开普通文件并返回 `VerifiedDurableCopy { asset_hash, rel_path, bytes, via_alias, identity, held_file }`。
   - 统一内联阈值 `INLINE_DURABLE_VERIFY_MAX_BYTES = 16 * 1024 * 1024`，有界并发 `Semaphore::new(4)` 仅调用 `try_acquire_owned()`；超过阈值或信号量满额立即返回 `NeedsBackgroundHash` 转入后台（每 `256 KiB` 块间检查 `CancellationToken`，如实声明当前已进入内核的单块读完后退出）。
   - `held_file` 保持打开直至按 `hash` 分片的 `AssetCoordGate` 与 `BEGIN IMMEDIATE` 提交裁决点，再次相对可信根轻量 `fstatat` 核对 `rel_path` 仍指向同一 `VerifiedFileIdentity`。
   - `db.get_asset(hash)` 直接命中严格优先于 `alias_target(hash)`；主路径失效查 `asset_source` 存活候选时，核对 `promote_asset_path` 受影响行数 `> 0`（`0` 行则有界重读重探至多 2 次）。
2. **Flow 入库前置 `expected_hash` 门禁（`crates/core-index/src/ingest.rs:211-218, 525-600`、`crates/daemon/src/flow_delivery.rs:1496-1553`）**：
   - 新增 `ingest_flow_expected_with_pair(staged_file, staged_identity, expected_hash, ...)`，将 `grant.content_hash` 作为前置参数传入。
   - 在受控 `staged_file` 句柄上流式算出 `computed_hash` 后、**任何目标目录创建、隐藏临时件写入、文件发布或 SQLite 读写之前**，先比对 `computed_hash == expected_hash`；失配立即返 `Err(IndexError::HashMismatch)`（正本、临时件、索引、来源、配对、回执新增全为 `0`），仅相对受限暂存目录按 `staged_identity` 清理本尝试暂存对象。

#### （2）已证明对象硬链与严格持久发布顺序

1. **保留既有放置算法与坏占位零破坏（`crates/core-index/src/ingest.rs:882-916, 1155-1217`）**：
   - 完整保留既有按来源设备分目录及 Live Photo 伴随件对齐放置计算逻辑（`ingest.rs:882-895`），仅替换文件系统访问、发布与清理底座。
   - 从 `TrustedLibraryRoot.pinned_root` 逐级不跟随创建/打开受限目标父目录句柄 `target_dir: ConfinedDirHandle`（Unix `mkdirat` + `openat(O_DIRECTORY | O_NOFOLLOW)`；Windows 逐级无 reparse 同卷目录句柄），记录本次新建的目录链供后续 `fsync`。原 `existing.rel_path` 损坏或被同名目录占位时，原占位一字不动，在 `0..10_000` 枚举新候选名 `candidate`。
2. **已证明对象硬链 vs 受控同卷复制 + 严格 `fsync` 顺序**：
   - **硬链分支**：仅当平台支持直接绑定已验文件对象的相对句柄 `linkat` 并立即经 `target_dir.fstat_nofollow(candidate)` 证实新链接的 `(dev_or_vol, ino_or_file_id) == staged_identity` 时，才采用硬链；**严禁先按可变暂存名发布再查身份，也严禁退回裸路径 `fs::hard_link(src, dest)`**。
   - **受控复制分支**：不能证明硬链对象时，在写方彻底退出后，从服务控制的同卷命名空间内的受控暂存对象复制到相对 `target_dir` 以 `O_CREAT | O_EXCL | O_NOFOLLOW` 新建的本尝试专属隐藏临时件 `tmp_name`（避免检查后再按可变名称改名或 `unlink`；如存在写方并发风险，发布前对完整隐藏件复核预期 BLAKE3 哈希）。
   - **不可颠倒的持久发布顺序**：
     1. `tmp_file.sync_all()`（`fsync(file)`）确保文件内容先落盘（硬链分支同样先确保已验对象内容已 `sync_all`）；
     2. 相对 `target_dir` 执行原子 `no-replace` 发布（`renameat_np(RENAME_EXCL)` / `renameat2(RENAME_NOREPLACE)` / Windows 句柄相对不覆盖重命名；遇 `AlreadyExists` 复用同一已同步 `tmp_name` 试下一候选名）；
     3. **`fsync` 最终父目录 `target_dir` 及本次新建的目录链**；
     4. 上述全部成功后，才执行 SQLite 索引/来源/配对写入并签发可重放回执。
   - **异常与父目录移动兜底**：若发布前持有的父目录已被外部移走导致物理落盘无法阻断，至少通过可信根复核确保**严禁登记错路径或签发回执**；成功或失败退出一律仅通过 `target_dir.unlink_if_same_identity(tmp_name, tmp_identity)` 与受限暂存句柄按 `staged_identity` 清理本尝试拥有对象，绝不按未绑定路径 `remove_file`。

#### （3）单一 `TupleAttemptSlot` 所有权、等待后复核与发布前裁决

1. **统一四阶段单槽（无旁路表、无完成布尔缓存）**：
   - 将 `FlowTaskRegistry` 升级为每个 `(peer, pairing_id, queue_sequence)` 唯一的 `TupleAttemptSlot`（基于 `0018` 的 `DbGrantSnapshot { state, lease_token, receipt_id, content_hash }`），分离「仅验盘」与「持新票据 `offer`」的数据结构：
     ```rust
     enum VerifyTrigger {
         /// 来自 flow.offer，携带有效 provider，检出坏件可经 CAS 重开拉取。
         OfferWithProvider(FlowFetchRequest),
         /// 来自无票据 flow.status，仅只读核验磁盘副本，严禁无票据拉取。
         StatusOnly(FlowTupleRef),
     }

     enum TupleOwnerPhase {
         /// 历史 completed 行正在后台流式验盘（SQLite 保持原 completed 与 old_rcpt 不动）
         VerifyingCompleted { trigger: VerifyTrigger, db_snap: DbGrantSnapshot },
         /// 待验途中被 suspend 暂停（驻槽屏蔽陈旧回执，等下次明确 offer）
         VerifySuspended { db_snap: DbGrantSnapshot },
         /// 活跃拉取 / #1668 同 hash 合并复用 / 导出 / 入库提交（state = 'active'）
         ActiveDelivery { db_snap: DbGrantSnapshot },
         /// 已证坏件但尚无新 provider 票据（保留历史 completed 行，对 status 返 cancelled 促重提）
         CorruptAwaitingOffer { db_snap: DbGrantSnapshot },
     }
     ```
   - 每个槽维护进程单调递增 `owner_gen: u64`、预约代次 `reserved_gen: u64`、当前 `lease_token`、`committing: bool`、`cancel: CancellationToken` 与 `exited: CancellationToken`。
   - **禁止使用 `verified_completed_tuples` 之类完成布尔集合**：任何回放（`status` / `offer` 重绑）均须按当前实盘证据核验副本（多个并发请求命中同一正在运行的 `VerifyingCompleted` 时可共享该次进行中的核验结果，但不缓存历史通过布尔值跨次跳过失效检查）。
2. **跨等待后强制重验与发布前最终裁决**：
   - 任何跨锁等待（`offer` 接管等 `old_exited`、`suspend` 等旧任务退出、取消、后台验真完成、同 `hash` 唤醒、发信号与清槽）在重取槽锁应用前，**必须逐一重新核对捕获的 `owner_gen` 与 `reserved_gen` 仍为当前值**；一旦失配说明已被新尝试接管，立刻放弃写入、仅读取现态返回。
   - **`0018` 旧手机同 `lease` `suspend` 歧义保守处理**：由于 `0018` 旧端 `flow.suspend` 不含尝试区分字段，若在 `suspend` 等旧尝试 A 退出期间同 `lease` 新尝试 B 已接管槽位（`owner_gen` 推进），迟到 `suspend` 失配后采取**不误停新尝试 B** 的保守策略（显式整单 `cancel_by_tuple` 仍可取消当前尝试）。
   - **第一处不可逆文件发布前完成最终内存-数据库裁决**：普通 Flow 在进入第一处不可逆文件发布前（`flow_delivery.rs:1496-1553` 之前）须进入 `TupleAttemptSlot` 短锁核对 `slot.current_owner_gen == my_gen && !cancel.is_cancelled()` 并置 `committing = true`（慢速文件读写、哈希、发布与等待严禁放在叶子锁内）；置 `committing = true` 后，后继接管者必须在锁外等待本次结案；若发布或写库失败，清理本次临时件后退出并释放所有权与 `committing`。
   - 同一双证门完整覆盖 `NET-20` 去重快路、`#1668` 同 `(peer, hash)` 合并复用（唤醒后同样跑完实盘持句柄核验）、`NET-22` 健康重绑（单事务 `rebind_completed_flow_grant_with_source_and_pair` 核对 `(state='completed', lease_token, receipt_id, content_hash)` 并保留原 `receipt_id`）与坏件重开 CAS（仅限 `VerifyTrigger::OfferWithProvider` 在过容量准入后以同快照条件翻为 `state='active', receipt_id=NULL`）。

#### （4）`0018` 零迁移旧手机坏件恢复契约与持久化区分

1. **严禁对已证坏件的 `completed` 返回 `not_found`**：
   - 实测生产旧端 iOS `DeliveryClassification.swift:105-112, 158-165` 与 Android `NativeFlowDeliveryPort.kt:279-284, 751-756` 均将 `flow.status` 返回 `"not_found"` 抛异常并分类为 `ItemFailure`（扣减单件失败预算）；对 `"active"` 则一直轮询不重提（`DeliveryPort.swift:505-516`、`NativeFlowDeliveryPort.kt:602-618`）。
   - 实测两端对 `"cancelled"` 均返回 `Cancelled` → `PathFailure("cancelled")`（iOS `DeliveryPort.swift:510-512`、Android `NativeFlowDeliveryPort.kt:611-614`），触发无损路径重试并重新发送携带新 `provider` 票据的 `flow.offer`，**且单件失败计数不增**。
2. **精确分流契约**：
   - **已证坏件且无新票据的 `completed` 元组**：槽位置 `CorruptAwaitingOffer`，保留 SQLite 历史 `completed` 行不被无票据请求篡改，对匹配 `lease_token` 的 `status` 返回 **`cancelled`**（必须经真实生产旧客户端解析测试证明会重新 `offer`、单件失败计数不增、无新 `offer` 桌面绝不拉取）；
   - **真未知元组 / 异 `lease_token` 查询**：继续按既有契约返回 `"not_found"`（`suspend` 返 `GrantNotFound`）；
   - **`VerifySuspended` 暂停态**：同 `lease` 查 `status` 返 `{ state: "active", receipt: None, task_running: false }`，绝不吐出未验旧回执；
   - **崩溃遗留 durable `active` vs 已验坏 `completed`**：重启后对真正崩溃遗留的 durable `active` 行继续沿用基线逻辑重试已持久 `grant`（见 `flow_delivery.rs:1765-1795` 与 `crates/daemon/tests/flow_delivery.rs:2398-2507`）；对已验坏的 `completed` 行严格等待携带新 `provider` 票据的明确 `flow.offer` 再通过 CAS 重开；
   - **与后续 `0019` 联测边界**：同 `attempt_id` 幂等反证挂接至后续引入相应 wire 字段的 `#2479`（`0019`）联测；本卡 `0018` 侧重点实测无 `attempt_id` 旧手机重试、同 `lease` 暂停歧义与无票据坏件恢复。

#### （5）复制回退高水位与同卷并发预留

1. **按实际卷分别预算（对照 `flow_delivery.rs:895-930`、`blobs.rs:1035-1051`）**：
   - 优先使用受控同卷物料一次原子发布（避免产生第二份副本）。
   - 当无法直接证明硬链而进入复制回退分支时，解析 `blob_store`、`staging` 与目标库目录各自所在物理卷（`dev_or_vol`），按实际卷独立累加所需空间；若三者位于同一卷，单次尝试的瞬时峰值预算必须覆盖：`剩余 blob 写量 + 完整导出（staged） + 完整复制（tmp） + 256 MiB 保留量`。
   - **同卷并发预留协调**：引入按卷索引的进程内 `VolumeSpaceReservation`（RAII 预留句柄，按阶段递减或结案自动归还），准入检查以 `available_space(vol).saturating_sub(reserved_on(vol))` 计算净余量，彻底消除两个并发尝试各自查询磁盘剩余空间导致双算可用容量。
   - **ENOSPC 安全退出与稳态 1x**：容量不足直接拒绝或安全退出并仅回收本次拥有物料（不误删他人文件）；结案后临时物料归零，崩溃孤儿由 `ResidueSweeper` 清扫，稳态严格满足 `AGENTS.md` 占盘 1x（`du -sh` 验收），复制回退瞬时高水位单独验证。

### 4. 测试与反证映射（红 → 绿 → 撤销回红）

| 用例编号 | 覆盖不变量与核心反证场景 | 红 → 绿 → 撤销回红闭环判据 |
| --- | --- | --- |
| `TC-CORE-038` / `TC-CORE-012` / `TC-CORE-013` | 0 字节 / 等长改写 / 同名目录 / 完好原件四态分流；**`staged` 哈希失配零副作用**；**`suspend` 等 A 退出期间 B 接管**（验证不误停 B）；**取消与首次不可逆文件发布争抢**；**本进程验真成功后磁盘被外部同长度改坏再查 `status`**（验证不靠布尔缓存吐假回执）；**真实生产旧端（iOS/Android）解析 `cancelled` 回包并重提 `offer`**（断言失败计数不增、无新 `offer` 不拉取）；重启后崩溃遗留 durable `active` 续拉 vs 已验坏 `completed` 等明确 `offer`；`0018` 无 `attempt_id` 旧手机重试与同 `lease` 暂停 | 失配组正本/临时件/索引/来源/配对/回执新增全为 `0`；等待后失配的 A 或 `suspend` 对 B `0` 干扰；取消赢在发布前 `0` 落盘；同进程外部改坏后绝不重放假回执；生产旧端收 `cancelled` 后自动重提 `offer` 且失败计数为 `0` → 撤回单槽 `owner_gen` 复核、发布前裁决、去布尔缓存或改返 `not_found` 即回红 |
| `TC-CORE-039` | **同父目录替换临时名**、**发布前移动持有目录**（严禁登记错路径或签回执，安全回收本次残留）、**发布后父目录 `fsync` 失败**三种门闩；**仅够导出不够再复制的可控盘满**及**两个并发尝试争同卷容量**；原路径坏占位一字未动而另名安全补写晋升；保留来源设备分目录与 Live Photo 伴随件对齐；`asset_source` 晋升 `0` 行重试与 `asset_alias` 直接命中优先；稳态 `du -sh` 1x 与复制瞬时高水位独立验收 | 三种发布门闩均 `0` 误签回执与 `0` 错路径登记；可控盘满与双并发尝试按同卷预留安全拒绝并清零本次临时件；原占位字节与类型一字未动；稳态 `du -sh` 严格 1x → 退回先硬链后查身份、省去父目录 `fsync` 或撤掉同卷预留即回红 |
| `TC-SOAK-018` | **健康完好副本跨设备/重提零网络重传正例**（原图网络 payload = `0`、健康重绑保留原 `receipt_id`）；多设备同哈希并发 `offer`（`#1668` 复用同样经实盘核验与单槽双证门）、外部坏件注入与重启恢复 | 健康件零网络重传且回执不变；坏件修复后全库仅落 1 份经内容校验的正本、各 peer 均获有效回执，无孤儿 `staging` 或隐藏临时件累积 |

---

## 四、备选方案（未采纳）

1. **`#2478` 在释放空间前对每批候选做全文 BLAKE3 校验**：外置机械盘/慢速卷 `100 MiB/s` 下 `50 GiB` 视频初验 + 提交前复验耗时可达约 17 分钟，且与 `stat` 方案一样无法消除用户停留在系统确认弹窗期间的外部变动窗口；已拍板留待后续闲时后台完整性巡检独立评估。
2. **`#2478` 跨 RPC 绑定 QUIC 连接 ID 或仅靠进程内会话句柄锚定可信根**：`CtrlClient::call_inner`（`mobile_ffi.rs:1451-1474`）每次控制面 RPC 均新建短连接即关，跨 RPC 绑连接 ID 必在第 2 批假红；仅靠进程内会话句柄则无法防范 `daemon` 停机时换入同标记副本盘重启后新建计划。
3. **`#2480` 仅用 `stat+size` 判定磁盘完好或使用进程内 `verified_completed_tuples` 缓存跳过复核**：无法拦截等长原地坏件（违背 `TC-CORE-038`），且进程内缓存布尔值会在外部同长度改坏后重放假回执。
4. **`#2480` 另建旁路 `PendingVerifyClaim` 表、先按可变名硬链再查身份，或对坏件返回 `not_found`**：双注册表在等待与未落库窗口产生竞态；先硬链再查身份会提前暴露错误对象且无法收回；生产旧端收到 `not_found` 会分类为 `ItemFailure` 消耗失败预算而非无损重提。

## 五、后果、最坏失效分析与明确不做

### 后果与代价

- **跨重启可信根增强拒绝**：外置盘卸载重挂后若操作系统分配了新的设备号，释放空间功能会保守拒绝直至用户通过受控选库或搬迁确认；该代价是有意的 fail-closed 安全折中。
- **桌面去重校验与发布开销**：`<= 16 MiB` 副本在有界并发内联流式算 BLAKE3，`> 16 MiB` 转后台不阻塞 15 秒控制面超时；发布增加文件与父目录链 `fsync`，换取崩溃后索引与实盘强一致；复制回退期增加一份同卷临时高水位预算并在结案前同步清零。

### 最坏失效分析

- **系统弹窗停留期外部变动（`#2478`）**：应用把请求交给系统回收站接口后、用户点击确认前，电脑端仍可能发生外部删盘或罕见的等长静默损坏；仅当系统回收站仍保有原件时可找回。
- **持久根句柄阻塞外置盘弹出（`#2478`）**：严格接入 `main.rs:972-991` 卸载前先失效、促停止再释句柄流程，防止描述符泄漏卡死弹出。
- **父目录在发布前被外部移走（`#2480`）**：操作系统层若在目录打开后允许并发移动父目录，通过提交门再次相对可信根复核确保绝不登记错路径、绝不签发回执并按物理身份回收本次拥有对象。
- **旧端 `cancelled` 恢复行为偏差（`#2480`）**：必须以真实生产旧端（iOS/Android）解析与重提测试把关，严禁仅靠 Rust 手工重提替代端侧验证。

### 明确不做

- 不在 `#2478` 释放流程引入全文 BLAKE3 读盘或闲时后台完整性巡检；
- 不在 `2480-A` 新增 SQLite `0019` 迁移或强依赖未开工的 `#2479`；
- 不覆盖或删除 `#2480` 目标路径上的既有坏文件或同名目录占位；
- 不修改 `.github/core-paths.txt` 规则或引入任何遥测上报。
