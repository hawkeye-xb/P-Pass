# 0.13 M3 iOS StoreKit 2 一次性买断与「30+7 试用 → 永久只读」技术方案

- 状态：已采纳
- 日期：2026-12-10
- 关联：#2356（iOS 一次性买断与试用机制）、#1732（0.13 照片查看与清理一体化）、[0.13 M3 手机端安全释放空间核心技术方案](2026-12-10-013-m3-safe-cleanup.md)、[0.13.3 四端查看原图、物理四桶缓存与实况交互技术方案](2026-12-10-0133-originals-and-four-bucket-cache.md)

## 结论

在严格遵守「零第三方 SDK、零外联门禁豁免、零价格字面量、零数据挟持」的前提下，为 iOS 端落地基于系统原生 `StoreKit 2` 的一次性买断与「30 天试用 + 一次性 7 天宽限 → 永久免费只读与取回」工程机制：

1. **原生 StoreKit 2 非消耗型商品**：定义个人终身版（`com.hawkeyexb.ppass.lifetime.personal`）与支持 Apple Family Sharing 的家庭终身版（`com.hawkeyexb.ppass.lifetime.family`），全链路走系统 `storekitd` XPC，不触碰 `URLSession`，`tools/check-egress.py`、`tools/check-disk-growth.py`、`tools/check-autostart.py` 全部原生零豁免通过；价格动态读取 `StoreKit.Product.displayPrice`，源码与多语言资源零价格字面量。
2. **单一写入/清理权限投影**：由 `EntitlementStore`（拟新建）与 `EntitlementState`（拟新建）投射唯一布尔值 `canWriteAndCleanup: Bool`。到期进入只读态后，浏览、播放、看原图、保存回相册、分享、配对管理与日志导出 100% 永久免费保留；仅拦截「开启自动备份」「立即备份」「挑几张传 / 文件导入」「释放手机空间」4 类写/删入口并弹出买断成果单。
3. **存量老用户双保险终身豁免**：结合 `tools/ios/stamp-version.sh` 的单调整数 `CFBundleVersion`（设阈值常量 `FIRST_PAID_BUILD_NUMBER`），以「升级首启检测历史 `pairing.json` / `OrderStore` 静默落盘 + `AppTransaction.shared` 签名收据 `originalAppVersion` 兜底校验」实现零弹窗、换机不丢的终身豁免。
4. **30+7 本机 Keychain 防重装试用账本与光明正大停机**：以 `TrialKeychainLedger`（拟新建，与 `KeychainIdentityStore` 同级 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，并在 `DisconnectManifest` 中标为 `.keep`）记录真实首次备份时间与活跃备份天数（≥ 3 天）；到期明确暂停自动备份与 `BGTask`、首页 `HeroCard` 明示状态，并复用 `DefinitiveNotices` / `NotificationAuthorization` 最多投递 1 条不含价格/促销词的纯状态本地通知。
5. **零冲突两阶段实施序列**：严格排在 Track A（PR #2353）与 M3 PR-2（iOS 安全释放空间）之后，按 `IAP-1`（核心引擎与单测）→ `IAP-2`（UI、门禁与通知接线）分两阶段拆卡实施。

## 背景

1. **架构与隐私约束**：P-Pass 坚持零云端账号体系、零遥测与严格出网白名单（`tools/check-egress.py`）。iOS 端内购与试用校验必须完全脱离自建后端与第三方 SDK，直接依托 Apple 系统原生 `StoreKit 2` 加密收据与本机 Keychain 完成。
2. **用户体验与合规边界**：
   - 照片已备份到用户自己的电脑，任何状态下不得挟持用户已有数据的浏览、回放与取回能力。
   - 审核员在未配对电脑的环境下必须可直接到达买断页并测试购买、恢复购买与 Offer Code 兑换（规避 App Store Review 2.1 拒信）。
   - 到期状态通知必须严守 Apple Guideline 4.5.4，不得包含价格或促销引导词汇。

## 决定

### 1. 公开工程原则

- **零第三方 SDK 与零外联例外**：100% 使用 iOS 16+ 系统原生 `StoreKit 2`（通过 `StoreKit2Client`（拟新建）封装系统 `storekitd` XPC 调用），不引入外部依赖，不新增 `URLSession` 网络请求，不修改 `tools/egress-allowlist.txt`，`tools/check-egress.py`、`tools/check-disk-growth.py`、`tools/check-autostart.py` 保持零豁免全绿。
- **零价格字面量**：源码与 `.strings` 资源中严禁硬编码任何商品定价金额。所有买断按钮金额一律动态读取 `StoreKit.Product.displayPrice`；商品元数据未加载完成时展示加载态或不含金额的按钮文案。

### 2. StoreKit 2 商品定义与本地离线测试配置

| 商品类型 | Product ID | Apple Family Sharing |
|---|---|---|
| 个人终身版（Non-Consumable） | `com.hawkeyexb.ppass.lifetime.personal` | 关闭 |
| 家庭终身版（Non-Consumable） | `com.hawkeyexb.ppass.lifetime.family` | **开启**（最多 6 名家庭成员共享） |

- **本地离线 `.storekit` 配置**：在 iOS 工程（`apps/ios/project.yml`）中附带本地 `.storekit` 配置文件，供模拟器与 XCTest 离线完整验证个人购买、家庭共享授权、家庭共享撤销/退款（`revocationDate != nil`）、免费态动态 `displayPrice` 展示与恢复购买。

### 3. 唯一权限布尔投影（`canWriteAndCleanup: Bool`）

全 App 只由 `EntitlementStore`（拟新建）维护状态，并经纯状态投影 `EntitlementState`（拟新建）对外暴露唯一布尔值 `canWriteAndCleanup: Bool`（遵循 `AGENTS.md` M.3 界面纯状态投影约束）：

- **`canWriteAndCleanup == true`（满足任一条件即全功能开放）**：
  1. **已购终身版或获家庭共享授权**：`Transaction.currentEntitlements` 存在上述任一 Product ID 的 `.verified(tx)` 且 `tx.revocationDate == nil`（同时存在时优先展示「家庭终身版」；App 启动时常驻 `Transaction.updates` 监听外部购买、家庭共享到达、Offer Code 核销与退款/撤销）。
  2. **早期存量老用户终身豁免**：满足第 4 节双保险判据。
  3. **处于 30 天免费试用期或一次性 7 天宽限期内**：满足第 5 节 Keychain 账本判据。
- **`canWriteAndCleanup == false`（试用到期 · 永久免费只读与取回态）**：
  - **永久 100% 免费保留**：图库与相册浏览（含 `OfflineMetadataIndex` 离线索引）、视频播放与 Live Photo 回放、查看原图、单张/多选批量保存回本地相册与分享、桌面端连接查看、诊断日志导出、断开与管理配对。
  - **严格拦截的 4 类写/删入口**：点击「开启自动备份」（`LiveBackend.setAutoBackup(_:)`）、「立即备份」、「挑几张传 / 从文件导入（`SingleTransferFilePicker` / `LiveBackend.picked`）」、「释放手机空间（全局及 `PhotosScreen` / `AlbumsScreen` 内联入口）」时，统一拦截并弹出 `BuyoutSummaryView`（拟新建）「30 天备份成果单」买断页。

### 4. 存量老用户双保险终身豁免

复用 `tools/ios/stamp-version.sh` 的单调递增整数 `CFBundleVersion` 编码规则（`((X*1000 + Y)*1000 + Z)*1000 + S`，例如正式版 `0.13.2` 对应 `13002999`），定义阈值常量 `FIRST_PAID_BUILD_NUMBER`（锁定为首个上线买断模块的正式版构建号）：

1. **升级首启静默豁免（读现状初始化）**：老用户覆盖升级后首次启动，若 `TrialKeychainLedger`（拟新建）尚未初始化，但检测到存储根已存在历史 `pairing.json` 或 `OrderStore`（`apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/OrderStore.swift`）中已有历史备份记录，立即在本地 Keychain 持久化 `grandfatheredEarlyAdopter = true`，0 网络、0 弹窗直接解锁终身完整版。
2. **换机 / 重装兜底（`AppTransaction` 签名收据校验）**：启动时读取 `try? await AppTransaction.shared`（仅读系统缓存签名收据，不弹 Apple ID 登录框；用户主动点击「恢复购买」时再调用 `AppStore.sync()` 与 `AppTransaction.refresh()`）。若 `.verified(let appTx)` 中 `Int64(appTx.originalAppVersion)` 存在且 `> 0 && < FIRST_PAID_BUILD_NUMBER`，立即置 `grandfatheredEarlyAdopter = true` 解锁终身完整版。

### 5. 30+7 本机 Keychain 试用账本与到期暂停机制

#### 5.1 本机 Keychain 防重装账本（`TrialKeychainLedger`，拟新建）

存储于本机 Keychain，安全属性与 `apps/ios/PPass/Live/LiveTransport.swift` 中的 `KeychainIdentityStore` 一致，采用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`（不同步 iCloud、同设备卸载重装不重置）；在 `apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/DisconnectManifest.swift` 中登记为 `DisconnectDisposition.keep`（断开配对不清除）：

- `firstBackupAtMs: Int64?`：首次成功完成 ≥ 1 张照片/视频备份入库的时间戳（未配对或从未成功备份前不启动倒计时）。
- `activeBackupDays: Set<String>`：发生过成功备份的自然日 `YYYY-MM-DD`，封顶记满 3 天后停止追加。
- `graceStartAtMs: Int64?`：用户主动点击「延长 7 天试用（仅一次）」的时间戳，`nil` 表示尚未使用。
- `cumulativeBackedUpCount: Int64` 与 `cumulativeFreedBytes: Int64`：纯本地累加统计，供 `BuyoutSummaryView`（拟新建）展示，换电脑配对不归零。
- `lastObservedNowMs: Int64`：单调推进时钟锚点，防止系统时间大幅回拨绕过试用，同时容忍跨时区 24h 正常波动。
- **到期判定**：当 `firstBackupAtMs != nil`、`effectiveNowMs - firstBackupAtMs >= 30 * 86_400_000` 且 `activeBackupDays.count >= 3` 时，基础 30 天试用已满；若 `graceStartAtMs != nil` 且 `effectiveNowMs < graceStartAtMs + 7 * 86_400_000` 仍保持 `canWriteAndCleanup == true`，超时后正式进入只读态。

#### 5.2 到期明确暂停自动备份与唯一 1 条纯状态本地通知

当权限状态首次从有效态跨入到期只读态时：

1. **暂停自动备份并保留偏好**：若自动备份处于开启态，明确暂停后台调度（停止 `BGTask` 与自动上传队列），但保留用户已勾选的备份范围偏好，待解锁或开启 7 天宽限后一键无缝恢复。
2. **首页卡片明示现状**：`apps/ios/PPass/Home/HeroCard.swift`（经 `HomeProjection.swift` 投影）明确展示「免费试用已结束，自动备份已暂停」，主按钮为「解锁终身完整版」，未使用过宽限时附次按钮「免费延长 7 天」。
3. **唯一 1 条纯状态本地通知**：接入 `apps/ios/Packages/PPassCore/Sources/PPassCore/Notifications/DefinitiveNotices.swift`（`DefinitiveEventMonitor`）与 `NotificationAuthorization.swift`（`NotifyToggle.canDeliver(_:)`）：仅当用户已开启通知开关且系统已授权通知时投递，绝不抢弹权限框；每轮到期最多投递 1 次；通知正文严禁包含价格或促销词（遵循 Apple Guideline 4.5.4）；用户开启 7 天宽限或完成买断后自动撤回该已投递通知。

### 6. 界面入口与中英双语 iOS 专属文案

#### 6.1 界面入口（无配对可达）

1. **设置页常驻入口**：在 `apps/ios/PPass/Home/SettingsScreen.swift`（「备份 → 更多」区域顶部）常驻买断状态行，未配对电脑也可直接打开 `BuyoutSummaryView`（拟新建）完成购买或兑换测试。
   - 未起算试用：`终身完整版`（副标题：`30 天免费全功能试用`）
   - 试用 / 宽限中：`免费试用中（剩余 X 天）`（右侧/副标题：`终身解锁`）
   - 已到期只读：`试用已结束（只读模式）`（高亮引导：`解锁完整版`）
   - 已解锁：`已解锁终身完整版`（标注：`个人版` / `家庭共享版` / `早期支持者`）
2. **买断页底部合规操作行**：
   - `恢复购买 / Restore Purchases`（调用 `AppStore.sync()` + 刷新 `AppTransaction` 与 `currentEntitlements`）
   - `兑换代码 / Redeem Code`（调用 SwiftUI 原生 `.offerCodeRedemption(isPresented:)` / `AppStore.presentOfferCodeRedeemSheet`）
   - `为什么是一次性买断？ / Why one-time pricing?`（折叠/轻弹窗说明：无云端服务器、照片直存用户自己的电脑、一次性买断无隐形月费）

#### 6.2 中英双语文案表（落盘 `IOS.strings`，严禁写入 Android `strings.xml`）

按 `tools/ios/gen-strings.py` 与 `tools/check-i18n-split.py` 规范，本模块全部文案仅写入 iOS 专属表 `apps/ios/PPass/Resources/en.lproj/IOS.strings` 与 `apps/ios/PPass/Resources/zh-Hans.lproj/IOS.strings`，不污染 Android 文案资源。下表中 `%@` 价格占位符一律来自 `StoreKit.Product.displayPrice`：

| 位置 / 键位语义 | 简体中文（`zh-Hans`） | 英文（`en`） |
|---|---|---|
| 设置常驻行（未开始） | `终身完整版（享 30 天免费试用）` | `Lifetime Full Access (30-day free trial)` |
| 设置常驻行（试用中） | `免费试用中（剩余 %d 天）` | `Free Trial (%d days left)` |
| 设置常驻行（已解锁） | `已解锁终身完整版`（个人版 / 家庭共享 / 早期支持者） | `Lifetime Full Access Unlocked` (Personal / Family / Early Supporter) |
| 首页到期状态卡标题 | `免费试用已结束，自动备份已暂停` | `Free trial ended · Auto backup paused` |
| 首页到期状态卡正文 | `已备份到电脑的照片永远归你所有，在手机上浏览、播放实况与保存原图继续永久免费。解锁终身版即可恢复自动备份与释放空间。` | `Photos already on your computer stay yours forever. Browsing, Live Photos, and saving originals remain free. Unlock Lifetime to resume backups and free up space.` |
| 到期单次本地通知（纯状态无价格） | 标题：`自动备份已暂停` / 正文：`30 天免费试用已结束。已备份的照片仍可随时免费查看与取回。` | Title: `Auto Backup Paused` / Body: `Your 30-day free trial has ended. Backed-up photos remain free to browse and download anytime.` |
| 买断页主标题（到期 / 主动打开） | 到期：`你的 30 天本地备份成果单` / 主动打开：`一次买断，终身无月费` | Expired: `Your 30-Day Local Backup Summary` / Manual: `One-Time Unlock. Zero Monthly Fees.` |
| 成果统计卡（纯本地数字；英文 `$0 monthly fees` 为零月费说明文本，非商品定价） | `已向电脑备份原图与视频：%d 项` / `已为这台 iPhone 释放空间：%@` / `上传至任何云端：0 字节 · 每月订阅费：0` | `%d original photos & videos backed up to your computer` / `%@ freed up on this iPhone` / `0 bytes uploaded to any cloud · $0 monthly fees` |
| 买断按钮 1（个人版） | `个人终身版 — %@（一次买断）` | `Personal Lifetime — %@ (One-time)` |
| 买断按钮 2（家庭版） | `家庭终身版 — %@（支持苹果家庭共享，最多 6 人）` | `Family Lifetime — %@ (Apple Family Sharing, up to 6)` |
| 一次性 7 天宽限按钮（未用过时显示） | `还需要一点时间？免费延长 7 天试用（仅一次）` | `Need a bit more time? Extend trial by 7 days (once)` |
| 页脚操作链接 | `恢复购买` · `兑换代码` · `为什么是一次性买断？` | `Restore Purchases` · `Redeem Code` · `Why one-time pricing?` |

### 7. 核心验收不变量（`INV-IAP-1..8`）

| 编号 | 不变量定义（条件 → 必然结果） |
|---|---|
| **INV-IAP-1** | **审核无配对可达 & 零硬编码价格**：全新安装未配对电脑时，从设置页 2 步内可打开买断页并拉起个人版/家庭版 StoreKit 支付面板与 Offer Code 兑换面板；全仓源码与 `.strings` 无任何硬编码商品定价金额字面量，按钮金额完全随 `Product.displayPrice`（含免费态）动态变化。 |
| **INV-IAP-2** | **老用户双保险终身豁免**：升级前本地已有 `pairing.json` 或历史 `OrderStore` 记录，或 `AppTransaction.originalAppVersion < FIRST_PAID_BUILD_NUMBER` 的用户，直接获得早期支持者终身解锁，不展示试用倒计时，永不触发到期暂停。 |
| **INV-IAP-3** | **真实使用起算与重装防刷**：未成功备份过任何照片前试用不倒计时；须同时满足「距首次成功备份 ≥ 30 天」且「累计 ≥ 3 个不同自然日有成功备份」才判定基础试用到期；同设备卸载重装后 Keychain 记录保留不重置，断开配对不清除 Keychain 试用记录。 |
| **INV-IAP-4** | **光明正大暂停与唯一 1 条合规状态通知**：试用到期瞬间自动备份明确切为暂停态、后台 `BGTask` 停止续传、首页卡片如实展示「自动备份已暂停」；已开通知时仅投递 1 次不含任何价格/促销词的纯状态通知（前后台切换绝不重发），开启 7 天宽限或买断成功后通知自动撤回且原自动备份状态一键恢复。 |
| **INV-IAP-5** | **只读态边界严密且零数据挟持**：到期只读态下，图库/相册浏览、视频播放、Live Photo 回放、查看原图、单张/批量保存回相册与分享 100% 正常可用；点击自动备份、立即备份、挑几张传/文件导入、释放手机空间 4 类写/删入口均 100% 拦截并弹出买断页。 |
| **INV-IAP-6** | **一次性 7 天宽限不可重入**：点击「免费延长 7 天」立即恢复完整功能 7 天并持久化 `graceStartAtMs`，宽限按钮永久隐藏；7 天再次到期后回到只读态且不再出现宽限入口。 |
| **INV-IAP-7** | **家庭共享与退款撤销实时联动**：收到家庭共享买断授权或 Offer Code 兑换 `Transaction.updates` 即时解锁；若发生退款或退出家庭组导致 `revocationDate != nil` 且无其他有效权益，重评后按实际试用状态回退。 |
| **INV-IAP-8** | **零外联门禁全绿**：不新增任何第三方依赖或 `URLSession` 请求，`tools/check-egress.py`、`tools/check-disk-growth.py`、`tools/check-autostart.py` 全部零豁免通过。 |

### 8. 与 `M3 PR-2 (iOS)` 的零冲突实施序列（两阶段拆卡）

为避免与在途 iOS 大改动抢占 `SettingsScreen.swift`、`HeroCard.swift`、`HomeProjection.swift`、`LiveBackend.swift`、`apps/ios/project.yml` 等共享入口文件，实施严格按以下顺序串行衔接：

**Track A（PR #2353）→ M3 PR-2（iOS 安全释放空间）→ IAP-1 → IAP-2**

| 阶段 | 范围与改动面 | 零冲突约束 |
|---|---|---|
| **IAP-1（核心引擎与离线单测）** | `PPassCore` 新增 `EntitlementState`、`TrialKeychainLedger` 协议与纯逻辑、`DisconnectManifest` `.keep` 登记；`PPass` 新增 `EntitlementStore`、`StoreKit2Client`、`TrialKeychainStore` 与 `.storekit` 本地配置及完整 XCTest（覆盖老用户豁免、30+7 Keychain 账本、家庭共享与退款撤销）。 | 不触碰 `HeroCard.swift`、`SettingsScreen.swift`、`LiveBackend.swift` 等 M3 PR-2 共享入口，可在 M3 PR-2 稳定后平滑合入。 |
| **IAP-2（买断 UI、通知与 4 类门禁接线）** | 新增 `BuyoutSummaryView`、写入 `IOS.strings` 中英双语文案；接入 `SettingsScreen.swift` 常驻入口与 Offer Code 兑换、`HeroCard.swift` / `HomeProjection.swift` 到期卡、`DefinitiveNotices` 单次状态通知；在 `LiveBackend.swift`、`SingleTransferFilePicker.swift` 及 M3 释放空间入口接入 `canWriteAndCleanup` 门禁与 `cumulativeFreedBytes` 累加。 | 在 M3 PR-2 合入 `main` 之后基于最新基线接线，一次性覆盖含安全释放空间在内的全部 4 类写/删入口。 |

## 理由

- **本质保证**：在无自建账号与无服务端校验的前提下，同时保证「用户已备份数据永不被挟持」「老用户无感终身豁免」「新用户完整体验真实备份价值后再决策」以及「零网络外联与零价格硬编码」。
- **标准对齐**：完全遵循 Apple 原生 `StoreKit 2`（`Transaction.currentEntitlements`、`Transaction.updates`、`AppTransaction.shared`、`.offerCodeRedemption`）、Keychain `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`、App Store Review 2.1 与 Guideline 4.5.4，以及仓内 M.3 纯状态投影与 `IOS.strings` 分端文案规范。

## 后果

- **兼容与维护**：不新增任何服务端协议字段或外部网络域名；Android 端不受任何影响（零共享文案污染）。
- **边界与限制**：
  1. 若用户主动抹除整机（出厂重置）且未登录原 Apple ID 恢复购买，本机 Keychain 试用账本会随系统抹除而重置；该行为符合无账号离线设计的预期边界。
  2. 离线启动时 `AppTransaction.shared` 依赖系统本地缓存签名收据，极端无缓存场景下需用户在买断页手动点击「恢复购买」触发 `AppStore.sync()` 与 `AppTransaction.refresh()`。

## 备选

- **引入第三方内购 SDK 或自建收据校验服务**：不采纳。违背零遥测、零外联红线，且引入额外的隐私合规与运维复杂度。
- **在源码或 `.strings` 中硬编码商品价格**：不采纳。无法适配全球多币种本币定价与 App Store Connect 侧价格调整，且容易在审核时与系统支付面板展示不一致。
- **试用期从 App 首次安装即开始倒计时**：不采纳。用户在尚未配对电脑或未成功备份任何照片前就开始消耗试用天数，无法让用户真实体验核心价值。
