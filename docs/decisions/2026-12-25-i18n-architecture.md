# 四端统一 i18n 工程化架构方案（中立注册表、6 桶解耦、离线生成与并行多语言 CI）

- 状态：已采纳
- 日期：2026-12-25
- 采纳：产品负责人已确认采用加固版方案 A（四端中立统一 JSON 源 + 6 桶解耦 + 桌面 Web/Native 拆分 + 未支持语种统一默认回落英文）
- 关联：[#2466](https://github.com/hawkeye-xb/P-Pass/issues/2466)

## 背景与问题

P-Pass 四端（iOS / Android / macOS / Windows）与工具链当前在语种覆盖、文案真源、编译边界与 CI 校验上存在结构性失配，直接扩展德语（`de`）、日语（`ja`）及未来更多语种会产生高昂维护成本与漏翻风险。基于当前主仓核实，主要问题如下：

1. **iOS 已有四语但存在局部二元与生成器断链**：`apps/ios/PPass/Info.plist` 已在 `#2460`（见 [2026-12-23-ios-de-ja-localization.md](2026-12-23-ios-de-ja-localization.md)）声明 `en` / `zh-Hans` / `de` / `ja`，`apps/ios/PPass/Resources/{en,zh-Hans,de,ja}.lproj/` 每语各含 548 条（`InfoPlist.strings` 4 条、`IOS.strings` 287 条、`Localizable.strings` 250 条、`Localizable.stringsdict` 7 条复数）。但 `apps/ios/PPass/I18n/DiagText.swift`（L16）仍写死 `language.hasPrefix("zh") ? "zh" : "en"`，`apps/ios/PPass/Home/AboutScreen.swift`（L24）外链仍按 `isChinese` 二分；同时 `tools/ios/gen-strings.py`（L37）硬编码 `LANGS = {"values": "en", "values-zh": "zh-Hans"}`，仅从 Android 资源生成中英两语，iOS 的 `de`/`ja` `Localizable.*` 已与上游断链。
2. **Android / Desktop / 跨端协议 / 更新说明仅覆盖中英**：
   - `assets/i18n/{en,zh}.json` 仅 7 条跨端协议键（`err.*` / `diag.*`）且仅中英；
   - Android `apps/android/app/src/main/res/values{,-zh}/` 含 `strings.xml`（250 条 `<string>` + 7 条 `<plurals>` = 257）与 `strings_android_only.xml`（178 条 `<string>` + 11 条 `<plurals>` = 189），`res/xml/locales_config.xml` 仅声明 `en` / `zh`，`AppLanguage.kt` / `DiagText.kt` / `AboutScreen.kt` 均为中英硬编码；`apps/android/app/lint-baseline.xml` 冻结了 12 条 `PluralsCandidate` 告警，`PhotosScreen.kt`、`MediaViewerState.kt`、`HomeScreen.kt` 存在 3 处固定日期格式；
   - Desktop `apps/desktop/src/i18n/{en,zh}.json` 含 454 条键且仅中英，`apps/desktop/src/lib/i18n.js`（L17/L75）写死 `LANG_PREFS = ["system", "zh", "en"]` 且 `t()` 缺键时直接返回裸 key，存在 12 处 `(s)` 或硬编码英文复数名词，缺少基于 `Intl.*` 的日期与数字格式化；`apps/desktop/src-tauri/tauri.conf.json` 的 NSIS 安装器仅声明 `["SimpChinese", "English"]`；`release/notes/` 及 `tools/release-notes.mjs` / `tools/make-update-manifest.mjs` / `UpdateNotes.kt` 仅支持 `zh`/`en`。
3. **Rust 与桌面纯前端文案强耦合，且多进程语言偏好割裂**：`crates/diag/src/keys.rs` 长达 1,068 行，强制登记全部 461 条键（7 条跨端协议 + 454 条桌面字典）；`crates/diag/src/lib.rs` 与 `apps/desktop/src-tauri/src/lib.rs`（L50）均通过 `include_str!` 在编译期嵌入整份 454 条桌面 JSON，但 Rust 侧实际渲染仅消费其中 10 条（`src-tauri` 托盘菜单与安装/库缺失原生弹窗 8 条、`crates/daemon/src/main.rs` L1361 `ui_text` 离线系统通知 2 条；其余 `ui.err_*` 以及 `crates/daemon/src/cli.rs` L279 引用的 `diag::keys::UI_STARTUP_MIGRATION_GUIDANCE` 均仅作为 key 经 IPC 或 stderr JSON 交前端渲染）。修改任意纯前端界面文案均会触发 Rust 重编。此外，桌面前端语言偏好仅存浏览器 `localStorage`，窗口未开前的托盘（`src-tauri` L84/L97）与 `daemon` 离线通知（`daemon/src/main.rs` L1364/L1370）只能按系统语言做 `zh/en` 二判且缺键时暴露裸 key。
4. **多语言校验脚本未闭环且写死二元**：`tools/check-i18n-split.py` 仅在 `justfile`（`i18n-split-check`）定义，尚未接入任何 `.github/workflows/*.yml`；该脚本与 `tools/check-dead-i18n.py`、`tools/check-i18n-leaks.py`、`tools/check-version-bump.sh`、`tools/ios/sim.sh`、`tools/just/checks.just`（L97 的 Android 副本校验写死 `for l in en zh`）多处硬编码 `en`/`zh`（注：`tools/ios/sync-i18n.sh` 已通过 `"$SRC"/*.json` 与 `diff -r` 动态同步），且缺少英文基准改动后的陈旧译文检测。

## 五条硬原则与设计理由

### 五条硬原则

1. **零跨语言混合**：非中文语种严禁出现汉字与全角标点，日语严禁残留简体中文独有字；仅允许逐键登记且附理由的显式白名单（如语言选择器中的语种自称 `Deutsch`、`日本語`、`简体中文`、`English`）。
2. **扩语言零业务代码改动**：语言列表、BCP 47 标签、复数规则类别、平台目录映射与脚本守卫全部由单一注册表驱动，业务代码禁止硬编码语种枚举或 `if zh else en` 分支。
3. **禁止裸露 key，必有英文兜底**：运行时遇到缺键或跨版本服务端下发的新 key 时，必须按整条/整会话回落英文，仍缺失则退回当前语言的通用兜底句，严禁向用户展示原始 key。
4. **不拖累构建且翻译随 key 同步到位**：采用确定性离线生成并提交产物，修改桌面纯前端文案零触发 Rust/FFI 编译；所有启用语种在合入前受键集对齐与逐键源指纹防陈旧门禁约束。
5. **多语言 CI 可并行互不依赖**：静态检查秒级覆盖全语种；受影响平台构建产物一次复用，按语言维度并行执行测试且互不阻断（`fail-fast: false`）。

### 设计理由（第一性原理与标准对齐）

多语言工程的本质是保证三件事：**单一语言元数据真源**、**按真实消费边界隔离且静态可验证的消息图**、以及**运行时确定性回落**。本方案对齐行业通行标准：语言标识遵循 **BCP 47**，复数类别遵循 **CLDR** 与 ICU「每分支写完整句、禁止片段拼接」原则，桌面前端直接采用 Web 标准 `Intl.PluralRules` / `Intl.DateTimeFormat` / `Intl.NumberFormat`，Android 遵循官方 Per-App Language 与 `locales_config.xml`，iOS 沿用原生 `.lproj` 资源包。我们刻意偏离两类重型做法：不引入全量 ICU MessageFormat 运行时解析器（仅支持单整数 `pluralBy`，避免嵌套语法与运行时体积膨胀），不做云端动态下发语言包（遵守离线自包含与零多余外联红线）。

## 目标架构决定（加固版方案 A）

### 1. 单一中立语言注册表与 BCP 47 规范

- 新增仓库根目录单一中立语言注册表 `i18n/locales.json`，**只存放客户端运行时与打包所需字段**：`code`、`nativeName`、`bcp47`、`aliases`、`androidDir`、`iosLproj`、`nsis`、`pluralCategories`、`scriptGuard`、`direction`。
- 官网外链映射与发布说明策略不进入 `i18n/locales.json`，由各自消费方独立维护，避免非客户端页面变化误触发客户端构建与打包。
- 首批采用规范 BCP 47 语言码：`en`（基准兜底）、`zh-Hans`、`de`、`ja`。
- **兼容迁移与默认回落口径**：老用户存量偏好 `"zh"` 经 `aliases` 兼容迁移至 `"zh-Hans"`；区域变体按匹配规则归入已支持语种（如 `de-CH`/`de-AT` → `de`、`en-GB` → `en`、`zh-CN`/`zh-SG` → `zh-Hans`）。**所有未支持语种与文字系统（明确包含 `zh-Hant`、`zh-TW`、`zh-HK`）在无对应语言包时统一默认顺延回落 `en`**，不隐式映射到 `zh-Hans`。

### 2. 6 个零耦合中立 JSON 源桶

将四端文案无损抽取至 6 个按真实消费者边界划分的中立 JSON 源桶（所有桶键集互不重叠）：

| 源桶路径 | 真实消费端 | 当前体量 | 职责边界 |
| --- | --- | --- | --- |
| `i18n/protocol/<lang>.json` | Daemon / Desktop / Android / iOS | 7 条 | 跨端协议 `err.*` / `diag.*`，生成 `assets/i18n/<lang>.json` 及双手机捆绑副本 |
| `i18n/mobile/<lang>.json` | Android + iOS | 约 257 条 | 双手机共用界面与复数，彻底解除 iOS 对 Android `res/` 目录的依赖 |
| `i18n/android/<lang>.json` | 仅 Android | 约 189 条 | Android 独有文案（通知渠道、应用内更新、后台/电池引导等） |
| `i18n/ios/<lang>.json` | 仅 iOS | 约 291 条 | iOS 独有文案（含 `InfoPlist` 系统权限说明 4 条与 `IOS.strings` 287 条） |
| `i18n/desktop-web/<lang>.json` | 仅 Desktop 前端 | 约 444 条 | WebView 纯前端界面与错误展示 |
| `i18n/desktop-native/<lang>.json` | Desktop 原生壳 + Daemon | 约 10 条 | 托盘菜单、安装位置/库缺失原生弹窗与后台守护进程离线系统通知 |

- **不建四端 `common` 短词桶**：高频短词（如“取消”“删除”“重试”“完成”）在不同端和不同语境下存在词性、性别、敬语与动词形态分叉（德语/日语尤为显著）；强行抽取四端短词桶会引入语义错配，并将一次局部文案微调放大为四端全量联动构建。
- **桌面拆分为 `desktop-web` 与 `desktop-native`**：`crates/diag/src/keys.rs` 精简至仅保留 Rust 实际渲染引用的 `protocol` + `desktop-native` 键（约十余条）；`crates/daemon/src/cli.rs`（L279）对 `diag::keys::UI_STARTUP_MIGRATION_GUIDANCE`（经 stderr JSON 交前端渲染的 `desktop-web` 键）的引用在 P1A 同步改为直接传字面量 key（与 `src-tauri` 的 `ui.err_*` 保持一致）。`crates/diag`、`src-tauri` 与 `daemon` 仅嵌入 `protocol` 与 `desktop-native`，不再 `include_str!` 444 条纯前端词条，彻底切断前端文案修改与 Rust/Cargo/FFI 编译的耦合。

### 3. 单整数 `pluralBy` 消息契约与本地化格式化

- 源 JSON 仅支持两类消息：① 普通字符串消息；② 基于单个整数变量（`pluralBy`）的基数复数（按该语种在 `i18n/locales.json` 中声明的 `pluralCategories` 提供完整分支，如 `en`/`de` 为 `one`/`other`，`zh-Hans`/`ja` 为 `other`）。
- 每条复数分支必须写完整句，禁止字符串片段拼接；支持命名参数在各语种中按语法顺序自由重排与重复引用（生成时分别映射为 Android `%1$s`/`%1$d`、iOS `%1$@`/`%1$ld`、Desktop `{name}`）。
- 业务空态（如“暂无照片”）独立建 key，不借用复数 `zero` 分支承载业务状态；**显式拒绝多变量复合复数**——若单条消息声明多个复数选择变量，生成器直接报错退出。
- Desktop 前端采用浏览器原生 `Intl.PluralRules`、`Intl.DateTimeFormat`、`Intl.NumberFormat` 替换现有 12 处 `(s)`/硬编码复数与固定 `MM-DD`/英文字节单位；处理来自 Rust 的 64 位整数（`u64`/`i64`）跨 JS `Number` 边界时须防超过 `Number.MAX_SAFE_INTEGER` 的精度截断并配单测守卫。Android 同步清理 `lint-baseline.xml` 中 12 条 `PluralsCandidate` 告警，并将 `PhotosScreen.kt`、`MediaViewerState.kt`、`HomeScreen.kt` 3 处固定日期格式升级为 locale-aware 格式化。

### 4. 确定性离线生成器与提交生成产物

- 实现无第三方依赖的确定性离线生成器 `tools/i18n/gen.py`（配合 `just i18n-gen` / `just i18n-check`），由 `i18n/locales.json` 与 6 桶源生成：
  - Android：`values-*/strings*.xml`、`res/xml/locales_config.xml`、`LocalesGenerated.kt`；
  - iOS：`*.lproj/{Localizable.strings,Localizable.stringsdict,IOS.strings,InfoPlist.strings}`、`LocalesGenerated.swift`；
  - Desktop：`locales.generated.js` 与按语言拆分的静态 JSON；
  - 跨端协议：`assets/i18n/<lang>.json` 及 Android/iOS 逐字节捆绑副本（`tools/ios/sync-i18n.sh` 已动态遍历 `*.json`，同步将 `tools/just/checks.just` L97 的 Android 副本校验泛化为读取注册表）。
- **确定性与可审阅性**：严格按端、按语言输出独立文件（避免多语 PR 冲突），键序与 XML/plist 属性稳定排序、固定 LF 换行，仅在文件内容实际变化时写盘以保护增量编译缓存；生成产物提交进 Git 并在 `.gitattributes` 标注 `linguist-generated=true`。
- `tools/i18n/gen.py --check` 同步校验「源 == 生成物」零漂移，以及输出目录下不存在已删除语种/桶残留的**孤儿生成文件**。

### 5. 逐键源指纹防陈旧（`reviewedSource`）

- 对归一化后的 `en` 源消息（文本、复数分支与参数签名）计算确定性指纹；各非英文语种文件逐键记录 `reviewedSource` 审校锚点。
- 当 `en` 源文发生纯拼写/标点微调且既有译文语义仍准确时，允许走**可审计的逐键原样保留通道**：显式记录新旧源指纹与保留理由并刷新 `reviewedSource`；**新增键、缺译、或参数签名/复数结构发生变更时严禁跳过**。
- 防陈旧校验在待合并树（merge tree）上执行全量比对，防止并行合入两个 PR 后产生陈旧或漏翻词条。

### 6. 运行时整条/整会话降级与桌面多进程偏好同步

- **整条/整会话降级**：单条消息或跨端诊断在当前语言缺键、或客户端收到更新版服务端发来的未知 key 时，按整条消息或整会话回落 `en`；若 `en` 仍未命中，退回当前语言的通用兜底句（如 `ui.err_generic`），绝不展示裸 key，也不拼凑半中半英混合句。
- **桌面多进程语言偏好同步**：用户在 Desktop 前端切换语言时，除更新 `localStorage` 外，额外落盘一份轻量共享偏好文件。主窗口打开前的托盘/安装弹窗（`src-tauri`）与后台 `daemon` 离线系统通知统一按 `共享用户偏好 → platform::adapter().system_locale() → en` 顺序解析语言并查 `desktop-native` 多语表，消除多进程语言割裂；若偏好文件缺失或损坏，平滑退回系统语言与英文，不阻断启动。
- **Android 离线切换保障**：在 `apps/android/app/build.gradle.kts` 配置 `bundle.language.enableSplit = false`，确保 AAB 分发安装后可离线无缝切换全部已启用语种。

### 7. 两层并行 CI 与 `impact.py` 路由

- **Tier 1（秒级全语种静态校验）**：将 `tools/check-i18n-split.py` 正式接入 `.github/workflows/ci-docs.yml`（`flow-tests`），并将 `check-i18n-split.py`、`check-dead-i18n.py`、`check-i18n-leaks.py`、`check-version-bump.sh`、`tools/just/checks.just`、`tools/ios/sim.sh` 全部泛化为读取 `i18n/locales.json`；叠加 `just i18n-check`（漂移 + 孤儿）与 `reviewedSource` 防陈旧校验，秒级覆盖全部启用语种。
- **Tier 2（按消费者与语言过滤的「编译一次 + 并行矩阵测试」）**：升级 `tools/ci/impact.py` 维护源桶/生成物到真实消费端 lane 与语言的映射（如修改 `i18n/desktop-web/` 仅触发 Desktop 前端与测试、零触发 Rust/Cargo/FFI；修改 `i18n/android/` 仅触发 Android；修改 `i18n/mobile/` 触发 Android + iOS）。每个受影响平台仅编译一次产物并复用，再通过 `strategy.matrix.lang`（`fail-fast: false`）并行执行各语种测试，同时确保汇总 gate job 在过滤后仍稳定上报。

### 8. App 外链防 404 口径与更新说明策略

- 核实 `site/src/pages/` 现状：官网首页已提供 `/`（`en`）、`/zh/`、`/de/`、`/ja/`，但 `faq.astro` 与 `privacy.astro` 当前仅存在于英文根路径与 `/zh/`。因此四端「关于」页外链统一约定：官网首页按当前语言分别跳 `/`、`/zh/`、`/de/`、`/ja/`；暂无对应语种的 FAQ 与隐私页在 `de` / `ja` 下统一指回英文 `/faq/` 与 `/privacy/`（`zh-Hans` 维持 `/zh/faq/` 与 `/zh/privacy/`），杜绝 404。
- 应用内更新说明在 P4 阶段由 `tools/release-notes.mjs` 与 Android `UpdateNotes.kt` 泛化为按注册表可扩展多语：`zh` / `en` 维持发版必填门禁，`de` / `ja` 支持可选提供、缺省自动回落 `en`，不拖慢小版本发布节奏。受 `.github/core-paths.txt` 更新链保护的 `tools/make-update-manifest.mjs`（当前 L156 写死 `{ zh, en }`）多语清单序列化改动**延后至 P4 实施前单独过更新链核心预审，不纳入本采纳方案的核心改动范围**。

### 9. 受 `.github/core-paths.txt` 保护的 2 处声明性改动预审

本方案严格仅预审以下 2 处用户已批准的核心路径声明性改动，范围限定于语言声明，后续 P2 / P3 实现 PR 将引用本采纳方案通过 `tools/flow/acceptance-gate.sh` 门禁：

1. **`apps/android/app/src/main/res/xml/locales_config.xml`**（归入 `+ apps/android/app/src/main/res/xml/**`）：仅在 `<locale-config>` 中新增 `de`、`ja`（由生成器与注册表保持同步），使 Android 13+ 系统应用语言设置与打包资源一致；不修改任何网络安全、备份、权限或签名 XML。
2. **`apps/desktop/src-tauri/tauri.conf.json`**（归入 `+ apps/desktop/src-tauri/tauri.conf.json`）：仅在 `bundle.windows.nsis.languages` 中新增 `"German"`、`"Japanese"` 并配套自定义安装页/恢复提示翻译；不修改 `security.csp`、`plugins.updater`（`pubkey`/`endpoints`）、`externalBin`、`identifier` 或权限能力文件。

> 注：`apps/ios/PPass/Info.plist` 的 `CFBundleLocalizations` 数组已在 `#2460`（依据 [2026-12-23-ios-de-ja-localization.md](2026-12-23-ios-de-ja-localization.md)）完成 `de` / `ja` 声明，本里程碑不重复修改；受更新链核心路径保护的 `tools/make-update-manifest.mjs` 也不在本方案授权范围内，延后至 P4 实施前单独过更新链核心预审。

## 备选方案（未采纳）

1. **建立四端 `common` 短词桶**：短词在德/日语下受语境、词性、敬语与动词形态影响极易误译，且修改高频短词会触发四端全量联动构建与测试膨胀，违背隔离边界。
2. **只抽共用层、保留三套端独有原生格式（XML / `.strings` / JSON 各自维护）**：源指纹防陈旧、参数签名校验、复数契约与防泄漏规则需维护三套解析器与三套转义逻辑，扩语种成本和隐性漂移风险成倍上升。
3. **构建期动态生成（不提交生成产物）**：破坏 IDE 与 `git grep` 静态导航、拉长各端本地与 CI 冷启动耗时，并使 Xcode / Gradle / Cargo 构建脚本强依赖 Python 运行环境与构建顺序。
4. **本轮同步迁移 iOS 至 `.xcstrings`（String Catalog）**：单文件聚合全语种易在并行翻译 PR 间制造合并冲突，且与按语言分文件生成及既有测试底座冲突，属于不必要的大范围迁移。
5. **繁体中文（`zh-Hant` / `zh-TW` / `zh-HK`）默认映射到简体中文（`zh-Hans`）**：跨文字系统静默替换与术语差异会直接损害可读性与预期；在正式提供 `zh-Hant` 语言包前统一顺延回落英文 `en`，规则明确且未来增包零历史包袱。

## 后果、最坏失效分析与明确不做

### 后果与代价

- 仓库新增 `i18n/` 中立源目录，生成产物继续提交进 Git（由 `.gitattributes` 标注 `linguist-generated=true` 降低 PR diff 噪音）；所有文案改动须统一改 `i18n/` 并运行 `just i18n-gen`，直接手改生成物会被 `just i18n-check` 拦截。
- Android 关闭 AAB 语言分包（`bundle.language.enableSplit = false`）会带来极小的纯文本 XML 体积增量，换取离线随时切换全部启用语种的确定性体验。

### 最坏失效分析

- **源与生成物漂移或残留孤儿文件**：Tier 1 `just i18n-check` 直接判红阻断合入。
- **修改英文基准词条漏同步译文**：`reviewedSource` 逐键源指纹门禁在待合并树直接拦截，杜绝陈旧译文进入主干。
- **运行时缺键或跨版本新 key**：按整条/整会话回落 `en`，仍缺则退回当前语言通用兜底句，不崩溃、不吐裸 key、不混显半句外语。
- **核心声明文件误改安全或更新配置**：本方案仅预审 `locales_config.xml` 与 `tauri.conf.json` 2 处核心声明文件且改动严格限定在语言声明节点（不触碰 `tools/make-update-manifest.mjs` 等更新链脚本），由既有配置锁定测试、独立评审与包级终验共同兜底。
- **桌面共享偏好文件缺失或损坏**：`src-tauri` 与 `daemon` 自动降级回 `system_locale() → en`，不影响托盘与守护进程正常启动或通知发送。

### 明确不做（防过度设计）

- 不引入全量 ICU MessageFormat 运行时解析器（不做嵌套 `select`、性别变格或多变量复合复数）；
- 不在本里程碑改造 RTL（从右到左）界面布局（仅在 `i18n/locales.json` 预留 `direction` 字段）；
- 不在本里程碑新增 `zh-Hant` 或除 `en` / `zh-Hans` / `de` / `ja` 外的其他语种译文；
- 不做云端动态热更新语言包（严守零多余外联红线）；
- 不做死词条自动删除（`check-dead-i18n.py` 维持既有 CI 硬门禁，命中死词条时仅报错并输出清单交人工审阅、不做自动删除，防误删动态或跨版本兼容键）；
- 不迁移 iOS `.xcstrings`，不在本里程碑翻译官网 FAQ / 隐私页，不修改 `.github/core-paths.txt`，也不在本方案中纳入 `tools/make-update-manifest.mjs` 更新链核心改动（留待 P4 实施前单独过更新链核心预审）。

## 验收不变量（`INV-1`..`INV-8`）与反证

| 编号 | 验收条件与反证 |
| --- | --- |
| `INV-1` 单一注册表与无改业务扩语言 | 业务代码不含硬编码语种枚举或 `if zh else en` 分支；反例：新增临时测试语言包仅改 `i18n/locales.json` 与 6 桶数据即通过构建、静态门禁与语言选择器校验。 |
| `INV-2` 零跨语言混合 | 非中文语种零汉字与全角标点，`ja` 零审定简体独有字，仅放行逐键带理由的显式白名单；反例：向 `de` 注入汉字或向 `ja` 注入简体独有字时门禁精准判红。 |
| `INV-3` 零裸 key 与整条降级 | 运行时缺键或跨版本未知 key 按整条/整会话回落 `en`，仍缺失退回当前语言通用兜底句；反例：删除测试键或注入未知诊断 `Reason` 时不崩溃、不显示裸 key。 |
| `INV-4` 单整数复数跨端等价 | 生成器对双计数倒序、重复引用、XML/引号/百分号转义、`.stringsdict` 槽位与 WebView `Intl.PluralRules`（含 64 位整数边界）均有 golden tests；反例：单条消息声明多个复数变量时生成器直接报错拒绝。 |
| `INV-5` 逐键源指纹防陈旧 | 修改 `en` 基准词条且未更新其他启用语言或其 `reviewedSource` 锚点时，门禁在待合并树上判红；新增键、缺译或参数签名变更走原样保留通道时同样判红。 |
| `INV-6` 桌面 Web/Native 解耦 | `crates/diag/src/keys.rs` 仅留 Rust 实际引用的 `protocol` + `desktop-native` 键；反例：修改 `i18n/desktop-web/en.json` 后 `crates/diag` 嵌入文件不变、不触发 Rust/Cargo 或 FFI 重编。 |
| `INV-7` 默认回落英文与存量兼容 | `zh-Hant` / `zh-TW` / `zh-HK` 与未知系统语言统一解析为 `en`，`de-CH` / `de-AT` 解析为 `de`，老偏好 `"zh"` 兼容迁移至 `"zh-Hans"`；反例：Locale 协商矩阵测试覆盖上述全部输入并断言结果。 |
| `INV-8` 编译一次并行测与包级验收 | Tier 2 每个受影响平台仅编译一次产物再分发语言矩阵（`fail-fast: false`）并行测试；iOS 归档 `.lproj/InfoPlist.strings`、Android AAB 离线切换、Windows NSIS 页面与 macOS 托盘/daemon 冷启动实包核验全部通过。 |

## 后续阶段交付序（Milestone #29：`i18n 工程化与四端多语言（德/日）`）

| 阶段 | Issue | 核心交付内容 | 前置依赖 |
| --- | --- | --- | --- |
| P0 | [#2466](https://github.com/hawkeye-xb/P-Pass/issues/2466) | 落盘本统一架构采纳方案（`docs/decisions/2026-12-25-i18n-architecture.md`） | 无（本卡） |
| P1A | [#2467](https://github.com/hawkeye-xb/P-Pass/issues/2467) | 建立 `i18n/locales.json`、6 桶中立 JSON 源、`tools/i18n/gen.py`、Rust/Web 解耦、跨端协议 `de`/`ja` | `#2466` |
| P1B | [#2468](https://github.com/hawkeye-xb/P-Pass/issues/2468) | 泛化全语种 CI 门禁、`check-i18n-split.py` 接入 CI、`reviewedSource` 防陈旧、`impact.py` 并行路由 | `#2466`、`#2467` |
| P2 | [#2469](https://github.com/hawkeye-xb/P-Pass/issues/2469) | Android 数据驱动改造、全量 `de`/`ja` 文案、`locales_config.xml` 核心声明、`enableSplit = false`、清理 12 条复数与 3 处日期债 | `#2466`、`#2467`、`#2468` |
| P3 | [#2470](https://github.com/hawkeye-xb/P-Pass/issues/2470) | Desktop 数据驱动与 `Intl.*`、多进程偏好同步、全量 `de`/`ja` 文案、NSIS `tauri.conf.json` 核心声明与 `920×600` 最小窗口验收 | `#2466`、`#2467`、`#2468` |
| P4 | [#2471](https://github.com/hawkeye-xb/P-Pass/issues/2471) | iOS 数据驱动收口、应用内更新说明可扩展多语（`tools/make-update-manifest.mjs` 实施前另走更新链核心预审）、四语商店截图入口统一与四端实包终验 | `#2466`–`#2470` |
