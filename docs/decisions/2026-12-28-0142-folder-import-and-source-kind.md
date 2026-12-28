# 外部素材目录零拷贝导入、写入中冷却与来源元数据持久化方案

- 状态：已采纳
- 日期：2026-12-28
- 采纳：已确认采用「Rust `import_media` 前置 `reference_only` 零拷贝拦截 + 写入中/封片中视频类型化独立冷却与持久化重试时钟 + 路径标准化与 `pathComponents` 逐段前缀校验 + 单一 `flow.offer` 协议源与 `flow_delivery` 元数据自包含持久化」方案（产品拍板见 [#2482 评论](https://github.com/hawkeye-xb/P-Pass/issues/2482#issuecomment-8139126539)，并吸收 `kimi-k3.1-pro` 与 `glm-5.3` 独立盲审的全部必补硬约束，作为 `0.14.2` 外部素材目录核心链路 `#2482` 的正式落地依据）
- 关联：[#2482](https://github.com/hawkeye-xb/P-Pass/issues/2482)、[本地授权目录作为照片和视频备份来源](2026-11-13-local-folder-media-source.md)

## 背景与源码根因证据

针对 Blackmagic Camera 等第三方相机 App 暴露的多 GB ProRes 外部素材目录，现有实现基于当前 `origin/main`（`00e2adfa`）逐行核实，存在四类结构性缺陷：

1. **零拷贝失败后先整份复制到沙盒再抛错丢弃，叠加多层重试放大占盘与空扫**：
   - `crates/transport/src/provider.rs:2597-2638` 的 `import_media_async` 仅拦截 `ImportFallback::AlreadyInStore`，其余所有引用失败（`NoPath` / `IdentityMismatch` / `HeadMismatch` / `ReferenceFailed` / `ChangedDuringImport` / `SharedReference`）一律进入 `import_by_copy`，把多 GB 视频整份写入 App 沙盒 `blobs/` 后返回 `by_reference = false`。
   - `apps/ios/PPass/Live/FolderImporter.swift:63-115` 收到 `r.byReference == false` 才检查 `acceptedFallbacks` 并抛 `FolderImportError`；且 `FolderImporter` 内层 `for _ in 0..<2` 与 `FlowEngine.swift:1484-1509` 外层 `importWithRetry` `0..<2` 未按错误分类区分，确定性引用失败会触发 **2 × 2 = 4 次**整份复制/空扫，直接违背「占盘 1x」红线。
2. **写入中/封片中视频触发 `Changed` 与 `Missing` 混为一谈，导致误跳过或提前计失败**：
   - `crates/transport/src/provider.rs:2737-2743` 在导入期检测到文件变化返回 `ImportFallback::ChangedDuringImport`；供数期 `SourceWatch::check`（`provider.rs:2368-2376`）返回 `SourceFault::Changed`。
   - 但 `apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/DeliveryPort.swift:466-470` 与 `DeliveryClassification.swift:131-136` 把 `.sourceChanged` 与 `.sourceMissing` 合并为 `.sourceMissing`，`FlowEngine.swift:1782-1791` 据此落库 `SKIPPED_SOURCE_MISSING` 并推进游标，正在录制的 ProRes 素材被静默跳过。
3. **相对路径按字符数 `dropFirst` 硬截断，分页枚举缺少单轮稳定快照**：
   - `apps/ios/PPass/Live/FolderMediaSource.swift:67-68` 直接写 `url.path.dropFirst(root.url.path.count + 1)`：当 `root.url` 与 `enumerator` 产出项在 `/var` vs `/private/var`、尾斜杠、同前缀目录（`/Foo` vs `/FooBar`）、Unicode NFC/NFD 组合形式或符号链接解析上存在差异时，会切坏相对路径甚至越界截断。
   - `FolderMediaSource.inScope(after:limit:)`（`:144-163`）每次分页都重新调用 `self.scan()` 全量递归枚举，多页遍历期间目录变更会导致漏项或重复，且无单轮稳定快照绑定。
4. **iOS 存在手抄 `FlowFetchRequestV2` 双轨协议，且桌面 `flow_delivery` 丢失 `source_kind` / `source_album` / `capture_at_ms`**：
   - `apps/ios/PPass/Live/TimelineWireV2.swift:118-159` 与 `SourceAlbumResolver.swift:84-116` 手抄一份 `FlowFetchRequestV2`，不仅漏传 `source_kind` 与 `pair_*` 字段，还与 `PPassCore/Proto/Messages.swift:710-747` 权威 `FlowFetchRequest` 产生双轨漂移。
   - `crates/storage/src/flow_delivery_repo.rs:18-37` 的 `FlowGrant` 未持久化 `source_kind`、`source_album`、`capture_at_ms`；`crates/daemon/src/flow_delivery.rs:3688-3707` 的 `resume_request` 将 `capture_at_ms` 硬编码为 `0` 且无 `source_album`；`source_hint_for_grant`（`:3915-3933`）只认 `"picked"` 与 `"library"`。因此，`source_kind = "folder"` 在首次传输与 daemon 重启续传时双双丢失并退化为 `"library"`；拍摄时间（`capture_at_ms`）在首次传输时并未丢失，仅在 daemon 重启后的 `resume_request` 续传路径丢失（被硬编码为 `0`），同时重启续传亦丢失 `source_album` 归属。

## 第一性原理本质与标准解

1. **零拷贝前置契约（Preflight Fail-Fast）**：引用策略判定必须在任何 blob 字节写入之前由 Rust 底层完成；外部素材目录明确声明 `reference_only = true`，底层只允许 `<= 16 KiB` 内联（`Small`）或同内容已持有去重，其余任何不可引用情形当场返回结构化错误码，做到**零额外落盘字节**。
2. **瞬态写入与永久缺失分离（Typed Fault + Deferred Cooldown）**：文件系统上「仍在写入/封片」是可收敛的瞬态，与「文件已删除」本质不同；应以独立故障类型进入持久化退避冷却队列（`next_retry_at` + 重试上限 + 轮次 deadline），既不丢文件也不堵住同目录已稳定素材，且在文件随后改名/删除时自然收敛到 `Missing`。
3. **路径段级规范化与单轮快照（Canonical Path Components + Round Snapshot）**：路径包含关系必须建立在同一时点、同一语义的真实路径规范化（`resolvingSymlinksInPath().standardizedFileURL`）与 `pathComponents` 逐段前缀比对上，绝不做字符串长度切片；分页遍历应绑定单轮物化快照。
4. **单一协议真值与自包含持久化（Single Wire Schema + Self-Contained Grant）**：线上 `flow.offer` 只保留一个权威模型，桌面 `flow_delivery` 持久化完整来源与拍摄元数据，使首次入库、去重快路与重启续传读取同一份事实。

## 验收不变量（`INV-2482-1`..`INV-2482-5`）

### `INV-2482-1`（零拷贝前置拦截、结构化原因码与精确供数授权生命周期）

- **条件**：通过外部素材目录（`FolderImporter`）导入任意大于 `16 KiB`（`INLINE_MAX_BYTES`）的文件，遇到路径不可达、`IdentityMismatch`、`HeadMismatch`、`ReferenceFailed`、`ChangedDuringImport`、`SharedReference` 或 `AlreadyInStore`；或导入后进入 `serve` 供数期直至确认/取消/失败/断开。
- **结果**：
  - **Rust 前置模式**：`BlobsProvider::import_media_with_epoch` 与 `mobile_ffi::import_media` 新增显式 `reference_only: bool` 参数（PhotoKit/MediaStore 维持 `false`，`FolderImporter` 固定传 `true`）。
  - **零写入前置判定**：当 `reference_only == true` 时，`import_media_async` 在进入 `import_by_copy` 之前完成全部 preflight 与 `import_by_reference`；仅 `ImportFallback::Small`（`<= 16 KiB` 内联）允许走小文件内联存储，且同进程已持有的同路径/同内容引用走去重不误杀；`AlreadyInStore` 仍按既有 `#1821` 逻辑拒绝复制（进程重启靠 `retire_provider_store` 清理，不落第二份拷贝）。其余任何回退原因（含 `SharedReference`、`IdentityMismatch`、`HeadMismatch`、`ReferenceFailed`、`ChangedDuringImport`、`NoPath`）**绝不调用 `import_by_copy`**，当场释放 `TempTag` 并返回结构化 `FfiError::ReferenceRejected { fallback, ... }`（或独立 `ChangedDuringImport` 变体），`blobs/` 净增字节为 `0`（日志仅记录枚举词，禁止打印绝对路径）。
  - **Swift 按错误分类驱动重试**：拆除 `FolderImporter` 无条件 `0..<2` 与 `FlowEngine.importWithRetry` 盲目重扫的叠加；确定性拒绝（`IdentityMismatch` / `HeadMismatch` / `NoPath` / `SharedReference` / `AlreadyInStore`）立即失败不再重试；`ChangedDuringImport` 不做当场空扫，直接转交 `INV-2482-2` 冷却；仅偶发瞬态 I/O 或 `NSFileCoordinator` 竞态允许最多 1 次有界重试，消除 4 次空扫。
  - **供数期安全作用域精确配对**：`FolderImporter.heldScopes` 严格以 `importId` 为键，在原生 `import_media` 返回 `ImportHandle` 后即刻建立并覆盖整个 `serve` 供数期（含 `awaiting_desktop_commit` 等待桌面落盘期间），所有出口（确认、取消、源删、源变更、失败、断开、`releaseHeld`、`deinit`）按 `importId` 幂等 `releaseImport` + `FolderScopeLease.close()`，绝不提前关闭仍在供数的安全作用域，也不泄漏未配对的 `startAccessingSecurityScopedResource`。
- **反例**：`reference_only = true` 导入大文件触发 `IdentityMismatch` / `HeadMismatch` / `SharedReference` / `ReferenceFailed` 时调用了 `import_by_copy` 写入 `.data`；或确定性错误触发 4 次导入循环；或 `release` 误按 hash 关掉另一活跃 `importId` 的 `FolderScopeLease`。

### `INV-2482-2`（写入中/封片中视频独立冷却、持久化退避、非阻塞轮次与状态迁移）

- **条件**：Blackmagic Camera 等应用正在持续写入或封片大视频，导致导入期抛出 `ChangedDuringImport` 或供数期 `SourceWatch::check` 报 `SourceFault::Changed`；同目录内同时存在其他已稳定素材；或在冷却等待期间原文件被改名/删除、或后台执行时间窗即将到期。
- **结果**：
  - **彻底拆分 `Changed` 与 `Missing`**：`ImportResult`、`DeliveryOutcome` 与 `DeliveryClassification` 独立表达 `.sourceChanged`（不再归入 `.sourceMissing`）。命中 `.sourceChanged` 时**不落 `SKIPPED_SOURCE_MISSING`、不推进跳过该项、不扣减单张失败计数 `attempts`**，同时释放本次失效 `ImportHandle` 与 `FolderScopeLease`，并清理桌面可能残留的半截 grant（`discardPartial`）。
  - **持久化冷却与重试上限**：在 `OrderStore` 为订单记录持久化冷却字段 `next_retry_at_ms` 与独立变化计数 `change_retries`（文件键以既有稳定 `mediaId` = `folder:<sourceId>:<opaqueItemId>` 为主，供 `reconcile` 跟踪同一相对路径；原地修改保留 `mediaId` 并刷新 `sourceVersion`）：
    - 退避梯度：`5s → 15s → 30s → 60s`（上限 `60s`），单文件连续变化上限默认 `MAX_CHANGE_RETRIES = 12`（约 10 分钟持续不稳定）；达到上限后转入用户可感知的「文件持续变动/等待稳定」待处理状态并提示用户，不静默丢弃也不无限空转。
    - `OrderStore` 查询待传批次时按 `next_retry_at_ms <= now_ms` 过滤，**冷却中的文件绝不阻塞同目录其他已稳定素材的发现与传输**。
  - **轮次 Deadline 与后台 Checkpoint**：当前活跃传输轮次在所有就绪稳定素材处理完毕后，若仅剩冷却中文件，仅在**剩余前台/后台租约时间窗足够覆盖最近一个 `next_retry_at_ms` 且未超过本轮冷却等待上限（默认 `ROUND_COOLDOWN_BUDGET_MS = 90s`）**时等待到期复试；若后台任务即将到期或超出预算，立即持久化 checkpoint 正常结轮（保留 `PENDING` + `next_retry_at_ms`，不堵游标），交由下一轮调度自动接续。
  - **`Changed → Missing` 迁移**：当冷却到期复查（`lookup` 返回 `nil`）或完整枚举后文件改名/删除（按现有规则旧相对路径缺席），订单由冷却中 `PENDING` 干净迁移至 `SKIPPED_SOURCE_MISSING`（若是改名，新相对路径分配新 `opaqueItemId` 作为新文件进入备份，桌面仍按内容哈希去重）。
- **反例**：写入中视频触发 `ChangedDuringImport` / `SourceFault::Changed` 后被标为 `SKIPPED_SOURCE_MISSING` 或扣减 `attempts`；或冷却中的视频卡住同目录其余稳定视频无法上传；或原文件已删却永远滞留在 `Changed` 冷却态无法迁移到 `Missing`。

### `INV-2482-3`（路径标准化、段级前缀严格校验、旧 Registry 兼容与单轮稳定快照）

- **条件**：`FolderMediaSource` 递归枚举授权目录并计算相对路径（包含 `/var` vs `/private/var`、同前缀兄弟目录 `/A/Clip` vs `/A/Clip2`、尾斜杠差异、Unicode NFC vs NFD 组合字符、目录内符号链接逃逸、`FolderRegistry` 已存旧格式路径）；以及 `inScope(after:limit:)` 多页分页遍历。
- **结果**：
  - **废除字符数 `dropFirst`**：`FolderMediaSource.walk` 与 `FolderPaths` 彻底移除 `url.path.dropFirst(root.url.path.count + 1)`。
  - **同源同点规范化 + `pathComponents` 逐段比对**：在同一次安全作用域内，将 `root.url` 与每个枚举项 `itemURL` 按同一语义执行 `resolvingSymlinksInPath().standardizedFileURL` 得到 `canonicalRoot` 与 `canonicalItem`；先逐段校验 `canonicalItem.pathComponents` 是否严格以 `canonicalRoot.pathComponents` 为前缀且长度大于根段数（`canonicalItem.pathComponents.count > canonicalRoot.pathComponents.count`）。
    - **符号链接与逃逸拒绝**：除枚举时跳过 `isSymbolicLink == true` 与 Finder alias（`"book"` 头）外，若解析真实路径后不满足段级前缀匹配（如父目录存在外部符号链接逃逸），**显式抛出 `FolderSourceError` 拒绝**，绝不静默截断或越界读取。
  - **Unicode NFC/NFD 归一化与存量 Registry 兼容**：
    - 新建相对路径统一按 **NFC（`precomposedStringWithCanonicalMapping`）** 规范化后逐段校验（拒绝 `.`、`..`、空段与绝对路径），保证 APFS/HFS+ 下相同文件名在 NFC/NFD 间稳定映射为同一个 `opaqueItemId`，且与 `MediaOrder` 的 UTF-8 字节序一致。
    - 对 `FolderRegistry` 历史上已按原始字节（可能为 NFD）落盘的 `items` 映射：**启动/查询时执行无损兼容查找**（先按精确 UTF-8 字节匹配，未命中再按 NFC 规范化键回退匹配已有 `opaqueItemId`，复用原 `opaqueItemId` 不产生重复 ID 或假 `Missing`，仅当同一目录下真存在 NFC 冲突双文件时保持原始字节区分并记诊断日志）。
  - **分页枚举绑定单轮稳定快照与未密封禁判缺席**：`FolderMediaSource` 为每轮对账物化一次有序快照（`RoundSnapshot`，按 `mediaId` UTF-8 字节序排序，绑定轮次 ID / 过期失效或 `after == nil` 时刷新），同一轮内 `inScope(after:limit:)` 的后续分页直接切分该稳定快照，不再每页重扫整棵目录树；轮次结束或 `markScanDirty` 时释放快照。**硬约束**：单轮分页快照若因后台中断、取消或枚举异常未能完成全量枚举密封（`sealed == false`），**严禁用于 `Missing` 缺席判定**，必须丢弃并在下一轮重建完整快照；目录或文件的权限错误（如授权失效、EACCES/EPERM、书签不可达）一律归类为 `SourceUnavailable` 或显式读取错误，**严禁冒充 `Missing` 误判源文件已删除**。
- **反例**：`/var/mobile/...` 根与 `/private/var/mobile/...` 子项截出坏路径；`/Root` 误匹配 `/Root2/a.mov`；目录内符号链接指向根外文件被放行；分页过程中每页重复 `FileManager.enumerator` 全量扫描导致跳项；后台中断导致的未密封半截快照被用来把未扫到的文件标成 `Missing`；目录/文件权限错误被静默吞掉冒充 `Missing`；或已有 NFD 旧映射在升级后被当成新文件重传或旧文件误判 `Missing`。

### `INV-2482-4`（单一 `flow.offer` 协议源、契约防漂移与桌面 `flow_delivery` 元数据自包含持久化）

- **条件**：iOS 发送 `flow.offer`（含普通相册、手选 `picked`、外部目录 `folder` 及 Live Photo 伴随视频）；桌面初次入库、去重快路（`try_complete_without_fetch` / `rebind_completed_flow_grant`）以及 daemon 崩溃重启后通过 `resume_request` 续传。
- **结果**：
  - **消除 iOS 手抄 `FlowFetchRequestV2`**：删除 `apps/ios/PPass/Live/TimelineWireV2.swift` 中的 `FlowFetchRequestV2`，统一由 `PPassCore/Proto/Messages.swift` 的唯一权威 `FlowFetchRequest` 承载全部字段（`source`、`source_album`、`source_kind`、`capture_at_ms`、`pair_group_id`、`pair_role`、`pair_kind`、`pair_primary_hash`）；`SourceAlbumAwareDesktop` 直接在权威 `FlowFetchRequest` 上补齐 `sourceAlbum` 与 `sourceKind`（目录来源填 `"folder"`，手选填 `"picked"` 且 `sourceAlbum = nil`，相册填 `"library"`）并序列化发送。
  - **跨语言契约测试锁死字段集**：新增 Rust ↔ Swift（及 Android `Proto.kt`）线协议 JSON fixture 契约测试，断言 `FlowFetchRequest` 编码输出包含 `source_kind`、`source_album`、`capture_at_ms` 与全部 `pair_*` 字段，防止后续演进漏字段。
  - **桌面 `flow_delivery` 完整持久化与 `sqlx` 迁移约束**：
    - 新增 SQLite 迁移（在 `#2479` 迁移号之后顺序递增，记为 `0020_flow_delivery_source_meta.sql`；若 `#2482` 先于 `#2479` 落地则按合入时最新序号顺排），为 `flow_delivery` 表追加三列：
      - `source_kind TEXT`（NULL/缺省时按既有 `source` 推导：`source = 'picked'` → `'picked'`，其余 → `'library'`）
      - `source_album TEXT`（可选来源相册/目录展示名）
      - `capture_at_ms INTEGER NOT NULL DEFAULT 0`
    - 同步更新 `crates/storage` 的 `sqlx` offline 元数据（若有 `.sqlx/` 缓存则一并刷新），确保旧表历史行升级零报错；**兼容旧 INSERT 默认值**（`capture_at_ms DEFAULT 0`，`source_kind`/`source_album` 允许 `NULL`），且**旧 UPDATE（`touch_active_flow_grant`、`rebind_completed_flow_grant`、`cancel_flow_grant`、`complete_flow_grant`）严禁覆盖擦除这三列**。
    - `FlowGrant` 结构体、`grant_select_sql!`、`upsert_flow_grant_at`、`checked_request` 与 `resume_request` 完整透传 `source_kind`、`source_album`、`capture_at_ms`。
  - **统一 `source_hint_for_grant` 与虚拟相册快照一致性**：
    - `source_hint_for_grant(grant: &FlowGrant)` 只读 `grant` 自身持久化字段（不再靠外部临时传 `request.source_album` 拼凑）：`grant.source == "picked"` 强制 `source_kind = "picked"` 且 `source_album = None`；否则优先取规范化后的 `grant.source_kind`（白名单 `"folder"` / `"library"` / `"camera"` / `"screenshot"`，缺省或非法回退 `"library"`）与 `grant.source_album`。
    - 首次入库、去重快路、rebind 与 daemon 重启 `resume_request` 走**完全一致的来源与拍摄时间**，且目录来源资产的 `source_album` 正确写入 `asset_source` 并触发 `sync_albums_snapshot_if_behind` 更新虚拟相册快照。
- **反例**：iOS 仍经 `FlowFetchRequestV2` 发包导致 `source_kind` 或 `pair_*` 在线上丢失；或桌面收到 `source_kind = "folder"` 后 `asset_source.source_kind` 仍落成 `"library"`；或 daemon 重启续传后 `capture_at_ms` 变回 `0`、`source_album` 丢失导致虚拟相册缺图。

### `INV-2482-5`（新旧端混跑双向兼容与数据库不可逆迁移边界）

- **条件**：「旧手机 × 新桌面」「新手机 × 旧桌面」混跑；以及桌面升级包含新增列迁移后的数据库行为。
- **结果**：
  - **旧手机 × 新桌面**：旧手机 `flow.offer` 不传 `source_kind`（或传 `None`），新桌面 `checked_request` 按 `source == Picked ? "picked" : "library"` 推导 `source_kind`，`capture_at_ms` 缺省为 `0` 沿用既有 EXIF/mtime 回退，行为与旧版 100% 等价。
  - **新手机 × 旧桌面**：`FlowFetchRequest` 的 `source_kind` / `source_album` 已在旧桌面 `crates/proto/src/msgs.rs:537-541` 预留且带 `#[serde(default)]`，旧桌面反序列化零报错（仅忽略 `"folder"` 退化为 `"library"`，不阻断传输）。
  - **迁移不可直接降级声明**：`sqlx` 嵌入式迁移为单向追加列，不支持新库直接由旧版二进制降级打开（若需回退须使用备份库），方案与发版说明明确该边界。
- **反例**：新手机发送 `source_kind = "folder"` 导致旧桌面反序列化报 `bad_request`；或旧手机缺省 `source_kind` 导致新桌面 `checked_request` 拒收。

## 详细设计：改动范围与关键契约

### 1. 改动文件清单

| 模块 / 文件路径 | 基线位置（`00e2adfa`） | 改动摘要 |
| --- | --- | --- |
| `crates/transport/src/provider.rs` & `crates/transport/src/mobile_ffi.rs` | `provider.rs:2239-2280, :2553-2757, :3057-3118`; `mobile_ffi.rs:734-747` | `import_media_with_epoch` / `import_media_async` / FFI `import_media` 增加 `reference_only: bool`；新增结构化 `ImportError::ReferenceRejected(ImportFallback)` 与 `FfiError::ReferenceRejected { fallback }` / `ChangedDuringImport`；`reference_only == true` 时在任何 `import_by_copy` 之前 preflight 拦截（仅放行 `Small <= 16 KiB` 内联与同路径/同内容已持有去重），绝不先拷贝再拒收。 |
| `apps/ios/PPass/Live/FolderImporter.swift` | `:6-153` | 传 `referenceOnly: true`；拆除盲目 `0..<2` 重试，按错误分类处理（确定性拒绝直接失败、`ChangedDuringImport` 映射为 `ImportResult.sourceChanged`、仅协调/瞬态 I/O 允许最多 1 次重试）；保持 `heldScopes[importId]` 精确覆盖整个供数期及全部退出路径。 |
| `apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/{FlowTypes.swift,DeliveryClassification.swift,DeliveryPort.swift,FlowEngine.swift}` & `Storage/{OrderTypes.swift,OrderStore.swift}` | `DeliveryPort.swift:460-470`; `DeliveryClassification.swift:116-143`; `FlowEngine.swift:1476-1565, :1782-1792` | 拆分 `.sourceChanged` 与 `.sourceMissing`；`OrderStore` 持久化 `next_retry_at_ms` 与 `change_retries`；`FlowEngine` 实现写入中视频独立退避冷却（`5s → 15s → 30s → 60s`，上限 12 次）、不扣 `attempts`、不阻塞同目录其他稳定文件、受限于轮次 deadline / 后台时间窗 checkpoint 结轮、支持 `Changed → Missing` 迁移。 |
| `apps/ios/PPass/Live/{FolderMediaSource.swift,FolderRegistry.swift}` | `FolderMediaSource.swift:42-163`; `FolderRegistry.swift:105-121, :249-265` | 废除 `dropFirst`；在安全作用域内对 `rootURL` 与 `itemURL` 同点 `resolvingSymlinksInPath().standardizedFileURL` 并按 `pathComponents` 逐段校验前缀；NFC 归一化与存量 `FolderRegistry` NFD 映射无损兼容查找；`inScope(after:limit:)` 绑定单轮物化快照 `RoundSnapshot`。 |
| `apps/ios/PPass/Live/{TimelineWireV2.swift,SourceAlbumResolver.swift}` & `apps/ios/Packages/PPassCore/Sources/PPassCore/Proto/Messages.swift` | `TimelineWireV2.swift:118-159`; `SourceAlbumResolver.swift:84-116`; `Messages.swift:710-747` | 删除 `FlowFetchRequestV2`，统一复用权威 `FlowFetchRequest`；`SourceAlbumAwareDesktop` 填充 `sourceAlbum` 与 `sourceKind`（`"folder"` / `"library"` / `"picked"`）；补充跨语言 wire JSON 契约测试。 |
| `crates/storage/migrations/0020_flow_delivery_source_meta.sql`、`crates/storage/src/flow_delivery_repo.rs` & `crates/daemon/src/flow_delivery.rs` | `flow_delivery_repo.rs:18-37, :141-230`; `flow_delivery.rs:3442-3500, :3688-3707, :3915-3933` | 迁移新增 `source_kind`、`source_album`、`capture_at_ms` 列；更新 `FlowGrant`、`grant_select_sql!`、`upsert_flow_grant_at`（旧 UPDATE 不擦列）；`checked_request` 校验并规范化 `source_kind`；`resume_request` 还原 `capture_at_ms` / `source_album` / `source_kind`；`source_hint_for_grant` 统一从 `FlowGrant` 持久化字段构造，覆盖首次入库、去重快路、rebind 与重启续传。 |

### 2. 路径标准化与边界单测矩阵（`INV-2482-3` 必过用例）

| 场景类别 | 输入样例（`rootURL` / `itemURL`） | 预期行为 |
| --- | --- | --- |
| `/var` vs `/private/var` | root `/var/mobile/App/Docs`，item `/private/var/mobile/App/Docs/A/clip.mov` | 规范化后段前缀一致 → 产出 `A/clip.mov` |
| 同前缀兄弟目录 | root `/private/var/Root`，item `/private/var/Root2/clip.mov` | `pathComponents` 段不匹配 → 显式报错拒绝 |
| 尾斜杠差异 | root `/Root/` vs `/Root`，item `/Root/sub/a.mov` | 规范化后一致 → 产出 `sub/a.mov` |
| Unicode NFC / NFD | 同名目录/文件含 `café`（NFC `U+00E9` vs NFD `e+U+0301`） | 归一化为统一 NFC 相对路径；旧 NFD registry 项可复用原 `opaqueItemId` |
| 符号链接逃逸 | 目录内 symlink 指向 `/private/var/Outside/secret.mov` | 枚举跳过且解析校验段前缀失败 → 显式拒绝，不跟随 |
| 相对段越界 | 含 `..` / `.` / 空段 / 绝对路径前缀 | `FolderPaths.normalize` 拒绝 `..` 与绝对路径，折叠 `.` |
| 根本身作为项 | `canonicalItem == canonicalRoot` | 段数不大于根 → 显式报错拒绝 |
| 分页稳定快照 | 轮次中分页 `limit = 2`，页间目录新增/删除文件 | 本轮分页严格按开轮 `RoundSnapshot` 返回不重不漏；下轮刷新发现变化 |

### 3. 测试与反证映射（红 → 绿 → 撤销回红）

| 不变量 | 验证层 | 核心测试与反证（撤掉修复必红） |
| --- | --- | --- |
| `INV-2482-1` | E1/E2（Rust `transport` + iOS `PPassTests`） | ① `reference_only = true` 面对 `IdentityMismatch` / `HeadMismatch` / `SharedReference` / `ReferenceFailed` 返回 `ReferenceRejected` 且 `blobs/` 0 字节写入（反证：去掉前置拦截后 `.data` 文件出现）；② `<= 16 KiB` 小文件内联正常通过、`AlreadyInStore` 走去重/拒绝不复制；③ 确定性拒绝仅调用 1 次 FFI（非 4 次）；④ 并发同 hash 多 `importId` 释放其一时另一 `FolderScopeLease` 仍有效，全出口关闭无泄漏。 |
| `INV-2482-2` | E1/E2（`PPassCoreTests` + `PPassTests`） | ① 模拟写入中文件持续变长触发 `ChangedDuringImport` / `SourceFault::Changed`：断言状态非 `SKIPPED_SOURCE_MISSING`、`attempts == 0`、`next_retry_at_ms` 按 `5s → 15s → 30s → 60s` 推进；② 同目录稳定文件在写入中文件冷却期间正常完成传输；③ 超 `MAX_CHANGE_RETRIES` 进入需关注提示态；④ 后台租约将到期时写 checkpoint 正常结轮；⑤ 冷却中文件被删除后下轮迁移至 `SKIPPED_SOURCE_MISSING`。 |
| `INV-2482-3` | E1/E2（iOS `PPassTests`） | 覆盖上表全部 8 类路径边界用例 + 存量 NFD `FolderRegistry` 迁移兼容复用 `opaqueItemId` + 分页 `RoundSnapshot` 稳定性测试 + 后台中断未密封快照禁判 `Missing`（丢弃重建）与权限错误不冒充 `Missing` 反证（反证：恢复 `dropFirst`、去掉快照密封门禁或将权限错误归入 `Missing` 后相应测试变红）。 |
| `INV-2482-4` | E1/E2（Rust `storage`/`daemon` + iOS `PPassTests`） | ① Rust ↔ Swift `FlowFetchRequest` JSON 契约测试校验 `source_kind`/`source_album`/`capture_at_ms`/`pair_*` 全部存在，且仓内不再存在 `FlowFetchRequestV2`；② SQLite 迁移测试验证旧库升新表、旧 INSERT 默认值、旧 UPDATE 不擦列；③ 桌面首次入库、去重快路、rebind、daemon 重启 `resume_request` 四个路径均完整保留 `source_kind = "folder"`、`source_album` 与 `capture_at_ms`，并刷新虚拟相册快照。 |
| `INV-2482-5` | E2（Rust `daemon` 契约测试） | 「旧手机缺省 `source_kind` → 新桌面推导 `library`/`picked`」「新手机带 `source_kind = "folder"` → 旧结构反序列化兼容」双向测试全绿。 |
| 真机闭环 | E3（iPhone 17e + macOS/Win 桌面） | Blackmagic Camera 真实目录多 GB ProRes 录制中/封片后备份：验证 `by_reference = true`、App 沙盒 `du -sh` 占盘 1x 无拷贝增长、录制中视频冷却后自动传完、重启桌面续传后 `asset_source.source_kind == "folder"` 且拍摄时间与相册名不丢失。 |

## 后果与代价

- **外部目录不可引用文件不再静默兜底**：`reference_only = true` 严格守住 1x 占盘，若遇特殊文件系统导致 `TryReference` 失败会显式报错，后续若需特例须单独评估而非静默复制。
- **写入中视频延迟完成**：处于持续录制的 ProRes 文件需等封片稳定并在冷却窗口到期后才开始正式传输，但不会丢文件也不阻塞其他素材。
- **单向数据库迁移**：桌面新增 `flow_delivery` 列后无法直接由旧版二进制降级运行，符合 `sqlx` 嵌入式迁移既有约束。
- **本方案明确排除项**：不纳入无安全证明的 `iroh-blobs` `TryReference` 直移或 `evict_completed`（当前锁定版本 `blobs.delete()` 为 `pub(crate)` 且会破坏共享引用与崩溃恢复）。

## 备选（未采纳）

- **保留复制回退、事后删除沙盒副本**：多 GB ProRes 先写满手机存储再删仍会触发 iOS 磁盘满崩溃与严重闪存磨损，且 `iroh-blobs 0.103.1` 无公开单条删除 API，不可行。
- **遇到 `Changed` 直接标成单文件需手动重试（Issue 选项 B）**：Blackmagic 连续拍摄场景下几乎必然撞到正在封片的视频，要求用户反复手动点重试体验断裂；自动有界冷却 + 超上限再提示兼顾自动化与可控性。
- **继续保留 `FlowFetchRequestV2` 手动补齐 `source_kind`**：双轨结构必然在后续协议演进中再次漂移漏字段，必须回归单一权威 `FlowFetchRequest`。
