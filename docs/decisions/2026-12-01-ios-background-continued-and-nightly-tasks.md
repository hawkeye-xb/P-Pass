# iOS 后台上传增强核心技术方案（夜间插电双通道与 iOS 26 `BGContinuedProcessingTask`）

- 状态：已采纳（产品负责人 2026-12-01 拍板：[拍板评论](https://github.com/hawkeye-xb/P-Pass/issues/2185#issuecomment-7308665595)）
- 日期：2026-12-01
- 关联：#2185（本方案）

## 结论

在遵守 iOS 后台沙盒与 App Store 审核规范、零额外系统 entitlement 的前提下，分两条正交通道重构 iOS 后台执行窗口，同步加固锁屏文件保护与手选后台续传：

1. **全系 iOS 16+ 双通道 `BGProcessingTask`（路径 B）**：保留 `com.hawkeyexb.ppass.backup`（`requiresExternalPower = false`，仅电量约束为 `true`）专跑白天探测梯与约束恢复；新增第二个长任务 `com.hawkeyexb.ppass.backup.nightly`（`requiresExternalPower = true`、`requiresNetworkConnectivity = true`），触发系统「插电自动关闭 CPU Monitor」机制，在夜间插电空闲时稳定清空积压与大视频。
2. **iOS 26+ `BGContinuedProcessingTask` 持续后台任务（路径 A）**：在 `Info.plist` 的 `BGTaskSchedulerPermittedIdentifiers` 新增通配符 `com.hawkeyexb.ppass.continued.*`（沿用现有 `UIBackgroundModes: processing`，无需 GPU entitlement，无需自建 Widget Extension / ActivityKit），通过 `@available(iOS 26.0, *)` 隔离；仅在前台用户主动发起上传、或前台正在传输切后台瞬间提交，由系统自动托管灵动岛与锁屏实时进度条，iOS 16–25 自动回退现有 `beginBackgroundTask` 30 秒宽限期。
3. **不变式与锁屏加固**：
   - `expirationHandler` 绝不调用 `engine.pause()` 置为永久暂停，统一关闭 `ExecutionWindow` 租约、发 `flow.suspend`、转 `WAITING(EXECUTION_BLOCKED)` 交由后台调度接力；
   - `FlowEngine.onAppBackground()` / `pickNext()` 将手选可跑条件放宽为「前台或持有持续后台窗口」，实现手选大视频退后台/锁屏不断连；
   - `StorageRoot` 与 `OriginalFetcher` 显式写入 `FileProtectionType.completeUntilFirstUserAuthentication`，消除锁屏后台写盘失败隐患。

## 背景

1. **本质约束与高负载冲突（#2185）**：iOS 禁止常驻后台服务；P-Pass 每张图/视频在传输前需经「PhotoKit 流式读盘 + BLAKE3 哈希 + iroh QUIC 端到端加密传输」，属于持续高 CPU 与高 IO 负载。
2. **单通道 `BGProcessingTask` 无法兼顾白天探测与夜间免 CPU 限流**：`apps/ios/Packages/PPassCore/Sources/PPassCore/Scheduling/BackgroundWakePlanner.swift` 当前只有一个长任务标识 `com.hawkeyexb.ppass.backup`。为兼顾白天探测梯与 5 小时周期兜底，其 `requiresExternalPower` 设为 `false`（仅电量约束为 `true`）。对照本机 `iPhoneOS26.5.sdk` 中 `BGTaskRequest.h:79-84` 实测确认：只有 `requiresExternalPower = true` 才会关闭系统 CPU Monitor；设为 `false` 时，即便设备在夜间已插电，高负载哈希与 QUIC 传输仍极易被系统提前收回租约。
3. **前台传输退后台/锁屏仅剩 30 秒且手选立即中断**：`apps/ios/PPass/PPassApp.swift`（`LiveLifecycle.scenePhase`）退后台仅向系统申请 `UIApplication.shared.beginBackgroundTask(withName: "ppass.finish")` 约 30 秒收尾宽限期；同时 `FlowEngine.onAppBackground()`（`apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/FlowEngine.swift`）检测到 `processingPicked` 会主动取消本轮循环、`pickNext()` 在非前台拒绝取手选条目，导致用户手选照片/大视频后切后台或锁屏即刻断传。
4. **触及核心路径**：落地本方案须修改 `.github/core-paths.txt` 圈定的 `apps/ios/PPass/Info.plist`（新增 `BGTaskSchedulerPermittedIdentifiers` 条目），按 `AGENTS.md` 红线 6 先落盘方案文档待产品负责人拍板。

## 决定

### 1. `Info.plist` 与能力边界（`apps/ios/PPass/Info.plist`）

- 在 `BGTaskSchedulerPermittedIdentifiers` 中保留现有 `com.hawkeyexb.ppass.backup` 与 `com.hawkeyexb.ppass.refresh`，新增两项：
  - `com.hawkeyexb.ppass.backup.nightly`（夜间插电长窗口 `BGProcessingTask`）；
  - `com.hawkeyexb.ppass.continued.*`（iOS 26+ `BGContinuedProcessingTask` 通配符前缀）。
- `UIBackgroundModes` 维持既有 `processing` 与 `fetch`，**不新增** `audio`、`location` 等非对称模式；`apps/ios/PPass/PPass.entitlements` 不申请 GPU entitlement（`com.apple.developer.background-tasks.continued-processing.gpu`），也不新建 Widget Extension / ActivityKit。

### 2. 决定一：全系 iOS 16+ 双通道 `BGProcessingTask`（路径 B）

在 `BackgroundWakePlanner`、`PlannedWakeScheduler`、`PPassBackgroundTasks` 中拆分白天与夜间两条独立 `BGProcessingTask` 通道（iOS 最多允许 10 条 `BGProcessingTask` 并发挂起，两条互不挤占）：

| 通道 Identifier | 职责 | `requiresExternalPower` | `requiresNetworkConnectivity` | 调度时机 |
|---|---|---|---|---|
| `com.hawkeyexb.ppass.backup` | 白天探测梯（10/20/40/80m）、约束恢复（Wi-Fi/电量）、5h 周期兜底 | 仅 `constraint == .battery` 为 `true`，其余 `false` | `true` | 沿用现有 `BackgroundWakePlanner.next(_:now:)` |
| `com.hawkeyexb.ppass.backup.nightly` | 夜间插电空闲清空积压与大视频（关闭系统 CPU Monitor） | 恒为 `true` | `true` | `hasBacklog == true` 时立即挂载（`earliestBeginDate = nil` 或按退避窗口），积压清零后仍可由周期兜底或下一轮发现重新挂起 |

- **`BackgroundWakePlan` 跟踪 `hasBacklog`**：在 `BackgroundWakePlan` 新增 `hasBacklog: Bool`（默认 `false`，兼容旧版 `background-wakes.json` 解码）；`PlannedWakeScheduler` 在积压非空时通过 `BackgroundTaskSubmitter` 同步提交 `nightly` 请求，积压清零后取消或不再重挂多余 `nightly` 唤醒。
- **单写者并发安全**：`PPassBackgroundTasks.register` 在启动完成前同时注册 `shortTaskIdentifier`、`identifier` 与 `nightlyIdentifier`；两条长任务即使被系统临近唤醒，`FlowEngine` 作为单写者 `actor` 保证轮次串行执行、不出现双写账本或双开传输会话。
- **断开配对统一清理**：`BGTaskSubmitter.cancelAll()`（及 `PlannedWakeScheduler.stop()`）统一撤销 `com.hawkeyexb.ppass.backup`、`com.hawkeyexb.ppass.backup.nightly`、`com.hawkeyexb.ppass.refresh` 全部已挂起请求，守住 MOB-93 断开配对不再后台唤醒的契约。
- **锁屏文件保护加固**：
  - `StorageRoot.resolve`（`apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/StorageRoot.swift`）创建/解析 `Application Support/PPass` 目录时，除 `isExcludedFromBackup = true` 外，显式设置 `FileProtectionType.completeUntilFirstUserAuthentication`（对齐 `RollingFileLog.swift` 已有做法）；
  - `OriginalFetcher.fetch`（`apps/ios/Packages/PPassMedia/Sources/PPassMedia/Originals/OriginalFetcher.swift`）创建临时目录与流式落盘文件时，显式写入 `attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]`，防止夜间锁屏状态下 PhotoKit 流式写临时文件被系统数据保护拒绝。

### 3. 决定二：iOS 26+ `BGContinuedProcessingTask` 持续后台任务（路径 A）

全部新 API 调用隔离在 `@available(iOS 26.0, *)` 边界内，iOS 16–25 编译与运行时零行为回退，继续使用既有 `beginBackgroundTask` 30 秒收尾宽限期：

- **执行窗口扩展（`ExecutionWindow`）**：新增 `continuedTask: Bool` 窗口位，并入 `open()`（`appActive || finishingTime || backgroundTask || shortTask || continuedTask`），并暴露 `hasContinuedTask` / `allowsPickedInBackground` 供引擎查询。`ProviderIdleParker` 通过 `window.observeLease`（`setEngineBusy(held)`）自动识别持续后台窗口处于活跃状态，不误 park QUIC 端点；窗口关闭后照常回收。
- **触发时机（严格前台用户发起）**：仅在以下前台路径提交 `BGContinuedProcessingTaskRequest(identifier: "com.hawkeyexb.ppass.continued.\(UUID().uuidString)", title: ..., subtitle: ...)`：
  1. 用户在前台手选单次传输（`picked` 入队）并启动传输；
  2. 用户在前台点击「继续 / 重试」启动备份；
  3. App 处于前台正在传输（`status.phase == .running` 且 `pending > 0` 或 `processingPicked`）切入后台的瞬间（`LiveLifecycle.scenePhase(.background)`）。
  禁止在纯后台静默唤醒（`BGAppRefreshTask` / `BGProcessingTask`）中提交 `BGContinuedProcessingTaskRequest`。
- **细粒度进度防 stalled 强杀**：
  - 将 `task.progress.totalUnitCount = Int64(max(totalItems, 1) * 1000)`；
  - 将当前在飞条目的 iCloud 拉取进度（`OriginalFetcher` `progress` 回调）与 QUIC 发送字节进度（`CurrentItem.bytesSent / totalBytes`）按权重折算到当前项的 `0...1000` 单位内，持续推进 `task.progress.completedUnitCount` 并节流调用 `task.updateTitle(_:subtitle:)`（仅显示通用标题与「正在备份第 X/Y 项」及已传百分比，不显示文件名以防锁屏泄露隐私），防止传输单个数百 MB 大视频期间因进度条长时间不动被系统判定假死（stalled）而强杀；
  - 全部完成或引擎转入空闲/等待条件时调用 `task.setTaskCompleted(success:)` 并关闭 `continuedTask` 窗口位（经 `CompletionOnce` 保证仅调用一次）。
- **`expirationHandler` 严守不变式（绝不误置永久暂停）**：
  - `BGContinuedProcessingTask` 的 `expirationHandler` 不区分「用户在灵动岛/锁屏点停止」与「系统资源/时长到期」；
  - 因此 `expirationHandler` **禁止**调用 `engine.pause()`（防止把系统回收误写为永久暂停标志，导致后续夜间后台永远不再跑）；
  - 统一执行 `BackgroundRun.expireContinued(engine:window:)`：只关闭 `window.setContinuedTask(false)` → 调用 `await engine.onLeaseExpired()` → 传输端口在独立非取消 `Task` 中发 `flow.suspend`（保住服务端半截分片）→ 引擎收口为 `WAITING(EXECUTION_BLOCKED)` 并由 `PlannedWakeScheduler` 交棒给后续 `BGProcessingTask`（含 `nightly`）接力。
- **放宽手选退后台打断条件（`FlowEngine`）**：
  - `FlowEngine.hasPickedReady()` 与 `pickNext()` 将手选可跑条件从 `isForeground()` 放宽为 `isForeground() || lease.allowsPickedInBackground`（仅当前台或持有 `BGContinuedProcessingTask` 窗口时为 `true`；普通 30 秒宽限期与纯后台静默唤醒仍为 `false`）；
  - `FlowEngine.onAppBackground()` 在 `lease.allowsPickedInBackground == true` 时不再立即取消在飞的手选轮次，仅在未拿到持续后台窗口时保留原打断行为，确保手选大视频退后台/锁屏持续完成。

## 理由

- **本质保证**：iOS 后台传输受限于两条硬约束——「无外部供电时的 CPU 限流（CPU Monitor）」与「退后台 30 秒挂起窗口」。单靠调大探测频率无法突破这两道系统闸门；必须把「夜间插电高吞吐清积压」与「用户刚发起任务后切后台/锁屏的即时续传」拆成两条各自匹配系统豁免条件的正交窗口，同时保住「不写永久暂停、不丢半截分片、锁屏可写盘、1x 占盘」四条既有不变式。
- **标准对齐**：完全对齐 Apple `BackgroundTasks` 框架官方设计——`BGProcessingTaskRequest.requiresExternalPower = true` 是官方关闭 CPU Monitor 的唯一合规声明；iOS 26 `BGContinuedProcessingTask` 是 Apple 为「用户主动发起、耗时较长的导出/上传任务」提供的官方持续后台执行与灵动岛/锁屏进度托管机制（无需自建 Widget Extension）。
- **无偏离**：不引入任何私有 API、无声音频/定位保活或跨进程共享锁，完全满足 App Store 审核与 `0xdead10cc` 防护要求。

## 后果

### 1. 预期改动清单（供后续拆卡实现）

| 模块 | 文件 | 改动摘要 |
|---|---|---|
| 核心配置（人控） | `apps/ios/PPass/Info.plist` | `BGTaskSchedulerPermittedIdentifiers` 新增 `com.hawkeyexb.ppass.backup.nightly` 与 `com.hawkeyexb.ppass.continued.*` |
| 调度与窗口 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Scheduling/BackgroundWakePlanner.swift` | 新增 `nightlyIdentifier`、`continuedIdentifierPrefix`、`hasBacklog` 及 `nightlySpec(_:now:)` |
| 调度提交 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Scheduling/PlannedWakeScheduler.swift` | 同步提交/取消 `nightly` 请求；`stop()` 覆盖新标识 |
| 执行租约 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Scheduling/ExecutionWindow.swift` | 新增 `continuedTask` 窗口位、`allowsPickedInBackground` 与 `BackgroundRun.expireContinued` |
| 后台薄层 | `apps/ios/Packages/PPassCore/Sources/PPassBackgroundTasks/PPassBackgroundTasks.swift` | 注册 `nightly` 与 `@available(iOS 26.0, *)` 持续任务、进度换算与 `updateTitle`、`cancelAll()` 补全 |
| 引擎与生命周期 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Flow/FlowEngine.swift`、`apps/ios/PPass/PPassApp.swift`、`apps/ios/PPass/Live/LiveBackend.swift` | 放宽手选后台可跑条件；前台触发/切后台挂载持续任务；状态流回推细粒度进度 |
| 锁屏文件保护 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/StorageRoot.swift`、`apps/ios/Packages/PPassMedia/Sources/PPassMedia/Originals/OriginalFetcher.swift` | 显式设置 `FileProtectionType.completeUntilFirstUserAuthentication` |

### 2. 代价、安全边界与回滚策略

- **代价与限制**：
  - `BGContinuedProcessingTask` 依赖 iOS 26+，且最终是否授予/何时回收仍由系统按设备热状态与内存压力裁决；被拒或不支持时无缝回退既有 `beginBackgroundTask` 30 秒宽限期，不阻塞传输。
  - 若用户在灵动岛/锁屏主动点停止，本轮按 `EXECUTION_BLOCKED` 优雅挂起而非全局 `PAUSED`，符合「不误杀夜间自动备份」优先原则；如用户需彻底暂停，仍由 App 内显式暂停按钮控制。
- **安全与隐私边界**：
  - 灵动岛与锁屏进度条仅展示通用任务标题（如「正在备份照片」）与计数/百分比，**不展示**原图文件名、相册名、电脑名或节点 ID，防止锁屏泄露隐私；
  - `FileProtectionType.completeUntilFirstUserAuthentication` 仅覆盖 App 私有容器下传输临时目录与存储根（开机首次解锁前仍受硬件加密保护），钥匙串身份继续沿用既有访问级别，不触碰 App Group 共享目录（杜绝 `0xdead10cc`）。
  - 临时文件仍由 `OriginalFetcher` 随项清理与轮次入口 `purgeLeftovers()` 兜底，严守 1x 占盘红线。
- **回滚策略**：
  - 两条通道完全向后兼容既有账本（`OrderStore`）与 `background-wakes.json`（`hasBacklog` 默认 `false`），无不可逆数据迁移；
  - 如遇系统兼容或审核问题，可按通道分别回滚：仅停用路径 A 时移除 `continued.*` 提交入口（退回双通道 `BGProcessingTask` + `beginBackgroundTask`）；若需彻底退回既有单通道，须同步停止提交 `com.hawkeyexb.ppass.backup.nightly` 并取消已挂起的 `nightly` 请求（或直接回滚整个实现 PR），零数据损失。

### 3. 验证方案

- **E1 / E2（宿主与模拟器单测）**：
  - `BackgroundSchedulingTests`：覆盖 `hasBacklog` 驱动双通道 `nightly` 提交（`requiresExternalPower == true`）与白天通道隔离、`cancelAll()` 全量撤单、并发唤醒单写者串行；
  - `FlowEngineIOSTests` / `PickedUploadTests`：覆盖 `allowsPickedInBackground` 放行手选退后台续传、`expireContinued` 仅发 `flow.suspend` 转 `EXECUTION_BLOCKED` 且**绝不**置 `control.paused() == true`、反证去掉保护后变红；
  - `OriginalFetcherTests` / `StorageRoot` 测试：断言落盘目录与临时文件具备 `completeUntilFirstUserAuthentication` 属性；
  - 细粒度进度换算单测：验证单张大文件在 iCloud 拉取 + QUIC 分片发送阶段 `completedUnitCount` 单调递增不卡死。
- **E3（iPhone 17e `iOS 26.7.3` 真机实测）**：
  - **路径 A 实测**：真机前台手选大视频/批量照片发起上传后立刻锁屏或切桌面，核实灵动岛与锁屏出现系统进度条、进度随字节发送平滑推进并完整落盘电脑端；在灵动岛点击停止后，核实日志出现 `flow.suspend`、无 `paused=true`、重新进 App 或后续唤醒可无损续传；
  - **路径 B 实测**：真机造积压队列后经 Xcode / `e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"com.hawkeyexb.ppass.backup.nightly"]` 及真实夜间插电锁屏静置，核实 `nightly` 通道被拉起、锁屏下写盘无权限报错且积压清空。

## 备选

- **备选 1：改走 `URLSession` 后台 HTTP 上传（`URLSessionConfiguration.background`）**
  - 不采纳。P-Pass 传输层采用 `iroh` P2P/QUIC 端到端加密与自定义分片断点续传协议，与 `URLSession` HTTP 通道完全不兼容；且 `URLSession` 后台上传任务要求先把文件完整导出为独立磁盘副本交由 `nsurlsessiond` 托管，直接违背「1x 占盘」产品硬规矩。
- **备选 2：维持单 identifier，按条件动态切换 `requiresExternalPower`**
  - 不采纳。iOS 同一 identifier 仅允许挂起一条请求，后提交会直接覆盖前一条。若为夜间关闭 CPU Monitor 而将单通道改为 `requiresExternalPower = true`，会直接覆盖白天的 10/20/40/80 分钟探测梯与 Wi-Fi 约束唤醒；反之则夜间插电永远拿不到免 CPU Monitor 窗口，二者必然互相顶替。
- **备选 3：静音音频（`UIBackgroundModes: audio`）或地理围栏（`location`）强行保活**
  - 不采纳。明确违反 App Store Review Guidelines 2.5.4，属于高风险拒审/下架红线，且会显著增加用户电量消耗与权限弹窗负担。
