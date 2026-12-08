# 0.13.2 核心传输底座（iroh 1.6.0、#1180 短窗换端）与 Android MediaStore 限条查询（#2318）

- 状态：已采纳
- 日期：2026-12-08
- 关联：#2318（Android MediaStore `maxGeneration()` 限条查询）、#2321（`iroh 1.6.0` 传输依赖独立升级）、#1180（断网恢复 3 秒未连中继提前换绑新 endpoint）

## 结论

在 `0.13.2` 中按三个相互解耦的小 PR 落地以下三项核心底座改动：

1. **#2318**：Android `MediaSnapshotSource.maxGeneration()` 在 API 30+ 改为 `Bundle` 传参（`QUERY_ARG_LIMIT = 1` + `QUERY_ARG_SQL_SORT_ORDER`）仅取第 1 条最大代次记录；API <30 保留兼容轻量读取路径，版本比较语义不变。
2. **#2321**：单独提交纯依赖升级小 PR，仅改 `crates/transport/Cargo.toml` 与 `Cargo.lock`（`iroh = "1.6.0"`、`iroh-blobs = "0.105.0"`、dev `bao-tree = "0.17.0"`），零 `.rs` 源码混改，独立合入并保留秒级回滚能力。
3. **#1180**：在 `#2321` 合入后，于 `crates/transport/src/provider.rs` 的 `online_endpoint()` 为当前旧 endpoint 设置 **3 秒短探测窗口**，3 秒内未连上中继 / 未上线即提前调用 `replace_endpoint` 换绑新 endpoint，并用剩余预算完成上线，总超时上限仍守住 15 秒，错误前缀保持 `did not become online`。

## 背景

### 1. #2318：Android `maxGeneration()` 全表扫游标开销

- `apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/order/MediaSnapshotSource.kt` 位于 `.github/core-paths.txt` 圈定的 `backup/order/**` 核心路径。
- 现状 `maxGeneration()` 以 `GENERATION_MODIFIED DESC` 查询 `MediaStore`，但未限制返回条数。当相册存量达到数万张照片与视频时，每次对账判断代次都要建立全表排序游标、扫描整张媒体表，仅为了读第 1 行最大值，带来不必要的 I/O 与延迟抖动。

### 2. #2321：`iroh 1.6.0` 依赖升级需独立验证与隔离

- 上游 `iroh / noq` 包含多项安全与网络层修复，需要跟进到 `iroh = "1.6.0"` + `iroh-blobs = "0.105.0"` + dev `bao-tree = "0.17.0"`。
- 已在 Windows 实测确认：上述版本组合在**零 `.rs` 源码改动**前提下可通过 workspace 编译；同时已验证单靠依赖升级不会自动解决 `#1180` 的断网恢复长等现象。
- `crates/transport/Cargo.toml` 与 `Cargo.lock` 属于传输核心路径，若与业务状态机改动混在同一个 PR 中，后续一旦出现传输回归将难以快速定位与单点回滚。

### 3. #1180：断网恢复后 `online_endpoint()` 白等满 15 秒

- `crates/transport/src/provider.rs` 属于核心传输路径。现有 NET-29 机制下，App 运行期间经历断网并恢复后，旧 endpoint 持有的 home relay 连接在部分网络环境下长达 15 秒无法连回。
- `online_endpoint()` 会一直等待旧 endpoint 直到撞满整个 15 秒总 deadline 才触发 `replace_endpoint`，导致每次网络恢复后的首次传输都白等 15 秒，直接拉长用户可感知的恢复耗时。

## 决定

### 1. #2318：Android `MediaSnapshotSource.maxGeneration()` 仅取 1 条

- **代码位置**：`apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/order/MediaSnapshotSource.kt` 及对应单测 `ContentResolverMediaSnapshotSourceTest.kt`。
- **API 30+（Android 11 及以上）**：
  - 使用 `ContentResolver.query(uri, projection, queryArgs, null)`，在 `Bundle` 中显式设置：
    - `ContentResolver.QUERY_ARG_LIMIT = 1`；
    - `ContentResolver.QUERY_ARG_SQL_SORT_ORDER` 按 `GENERATION_MODIFIED DESC` 排序（或等价 `QUERY_ARG_SORT_COLUMNS` + `QUERY_ARG_SORT_DIRECTION` 与现有筛选条件组合）。
  - 仅读取游标首行即关闭，避免 MediaStore 构建并遍历全表结果集。
- **API <30**：
  - 保持旧投影与轻量读取逻辑兼容，不引入 API 30 专属参数，避免老系统 `IllegalArgumentException` 或静默忽略 `LIMIT`。
- **不变式**：空库、单条、多条与跨代次变更下的返回值与版本比较语义与改前完全一致；单测需覆盖 API 30+ `Bundle` 参数断言与 API <30 回退路径。

### 2. #2321：`iroh 1.6.0` 纯依赖升级独立小 PR

- **代码位置**：仅限 `crates/transport/Cargo.toml` 与 `Cargo.lock`。
- **版本目标**：`iroh = "1.6.0"`、`iroh-blobs = "0.105.0"`、dev-dependency `bao-tree = "0.17.0"`。
- **边界约束**：
  - 本 PR 严禁夹带任何 `.rs` 源码或业务逻辑修改；
  - 先独立合入 `main`，再基于其上的 `main` 提交 `#1180` 实现，保证「依赖升级」与「恢复策略改动」可独立二分与秒级回滚。

### 3. #1180：`online_endpoint()` 3 秒短探测窗口 + 剩余预算换绑

- **代码位置**：`crates/transport/src/provider.rs` 中的 `online_endpoint()`、`replace_endpoint()` 及同文件虚拟时钟 / 恢复单测。
- **执行流程**：
  1. 维持单次 `online_endpoint()` 调用的 **15 秒总超时上限**（延续 NET-29 的单 deadline 语义，不叠加第二轮完整 15 秒）。
  2. 首先给当前旧 endpoint 分配 **3 秒短探测窗口**（不超过剩余总预算）：
     - 若 3 秒内旧 endpoint 连上中继并变为 online，直接复用返回，不打断在途流；
     - 若 3 秒到期仍未连上中继 / 未上线，不再等满 15 秒，立即调用 `replace_endpoint` 换绑新 endpoint，并用**剩余预算时间**（约 12 秒）等待新 endpoint 上线。
  3. 若在总 15 秒预算耗尽时仍未上线，返回错误并**保持 `did not become online` 错误前缀不变**，确保 Android / iOS 端既有 `provider_offline` 归类逻辑零回归。
- **验证要求**：使用可控时钟 / 故障注入单测覆盖「3 秒内自愈不换端」「3 秒未连上提前换端并在剩余预算内成功」「换端后仍离线在 15 秒总上限失败且保留 `did not become online` 前缀」三类路径，并附撤销回红反证。

## 理由

- **#2318 本质与标准**：本质是「只需要标量最大值（`MAX` / `TOP 1`）的只读探测，不应触发 `O(N)` 全表游标」。Android 官方自 API 30（Android 11）起在 `MediaStore` 中收紧 SQL 拼接并标准推荐使用 `Bundle` 携带 `QUERY_ARG_LIMIT` 与 `QUERY_ARG_SQL_SORT_ORDER` 实现限条查询；API <30 沿用兼容分支符合平台分级兼容标准。
- **#2321 本质与标准**：本质是「外部网络/传输栈升级与内部状态机变更正交隔离」。业界对核心依赖升级的标准做法是独立 PR 提交并单独过全量回归，确保任何异常都能通过单次 `git revert` 秒级回退，而不牵连业务代码。
- **#1180 本质与标准**：本质是在「避免轻微抖动误杀在途连接」与「避免僵死连接拖满长超时」之间取得有界平衡。业界长连接 / QUIC 客户端普遍采用**短窗口健康探测 + 有界快速重连（bounded fast-failover）**：3 秒足以覆盖正常 Wi-Fi 漫游与瞬时抖动自愈，同时把断网恢复卡死时的替换触发时间从 15 秒压缩到 3 秒，且外层 15 秒总预算继续守住上界不引入无限重试。

## 后果

- **正面**：
  - **#2318**：数万张图大库下 `maxGeneration()` 仅取 1 行，显著降低每次对账前的 MediaStore 查询开销与内存游标占用。
  - **#2321**：及时合入 `iroh / noq` 上游安全与网络修复，且依赖升级与 `#1180` 逻辑边界清晰、可独立回滚。
  - **#1180**：断网恢复后旧连接僵死场景的首传等待从 15 秒缩短至约 3 秒 + 新建握手耗时；正常切网 3 秒内可恢复的在途流不被误打断；总超时上限与 `provider_offline` 错误分类完全兼容。
- **代价与最坏失效**：
  - **#2318**：API <30 设备仍走旧兼容读取路径，无法享受 `QUERY_ARG_LIMIT = 1` 的内核层截断优化，但行为与现有版本一致、无回归。
  - **#2321**：若 `iroh 1.6.0` 在特定路由器或移动网络下暴露上游行为变化，因是独立 PR，可直接单点回滚而不影响其他改动。
  - **#1180 最坏失效**：若旧 endpoint 原本在第 4 秒即可自愈，3 秒短窗会提前触发 `replace_endpoint`，多付出约 1 秒换绑与重新握手代价；但总耗时仍显著优于原方案的 15 秒卡死，且外层仍严格守住 15 秒总超时上限，不会导致无界重试或破坏错误归类。

## 备选

- **#2318 备选：在排序字符串里拼接 `LIMIT 1`（如 `GENERATION_MODIFIED DESC LIMIT 1`）**
  - 不采纳。Android 11（API 30+）起 `MediaStore` 严格校验 `sortOrder` 字符串，拼接 `LIMIT` 会抛出 `IllegalArgumentException`，必须使用 `Bundle` + `QUERY_ARG_LIMIT`。
- **#2321 备选：将 `iroh 1.6.0` 升级与 `#1180` 逻辑修改合在同一个 PR 提交**
  - 不采纳。两者均触及核心传输路径，混改会放大评审与定位成本；一旦出现真机断连回归无法区分是上游依赖问题还是短窗换端策略问题，且丧失单点秒回滚能力。
- **#1180 备选 A：一收到 `network_change` 就无条件调用 `replace_endpoint` 换新连接**
  - 不采纳。移动端的 `network_change` 通知在 Wi-Fi 漫游、双卡切换、IPv6/IPv4 路由微调等轻微抖动场景下非常频繁；无条件换绑会主动撕毁原本 1–2 秒内可自愈的连接，误杀正在进行的在途传输流。
- **#1180 备选 B：将总超时从 15 秒直接缩短到 5 秒**
  - 不采纳。弱网或冷启动首次连接中继时，新 endpoint 本身可能需要超过 5 秒完成握手；直接压缩总超时会提高弱网下误报 `provider_offline` 的概率，而「3 秒短窗 + 剩余预算换绑 + 15 秒总上限」兼顾了快恢复与弱网容忍度。
