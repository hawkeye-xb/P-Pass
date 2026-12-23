# iOS 补齐德语（de）与日语（ja）全量界面本地化及 Info.plist 本地化数组声明

- 状态：已采纳
- 日期：2026-12-23
- 采纳：产品负责人已确认 iOS 端全量补齐德语（de）与日语（ja）界面本地化及跨语言防泄漏门禁，仅更新 Info.plist 的 CFBundleLocalizations 数组声明
- 关联：[#2458](https://github.com/hawkeye-xb/P-Pass/issues/2458)

## 背景

P-Pass iOS 端当前仅支持 `en` 与 `zh-Hans` 两种本地化语言（`apps/ios/PPass/Info.plist` 的 `CFBundleLocalizations` 仅声明 `en` 与 `zh-Hans`，`apps/ios/PPass/I18n/AppLanguage.swift` 仅包含 `.system`、`.zh`、`.en`）。同时，`apps/ios/PPass/I18n/L.swift` 中的 `L.s` 在当前语言子包缺键时没有英文回退链：Debug 构建会直接触发 `assertionFailure`，Release 构建则会向用户展示裸 key。

为支持德语（`de`）与日语（`ja`）完整界面本地化，需要在 `apps/ios/PPass/Info.plist` 的 `CFBundleLocalizations` 数组中新增 `de` 与 `ja`。该文件位于 `.github/core-paths.txt` 管控的核心路径内，按门禁要求（`tools/flow/acceptance-gate.sh`），须先将本采纳方案合入 `origin/main`，再在后续实现 PR 中落地代码与资源改动。

## 决定

### 方案采纳

1. **`apps/ios/PPass/Info.plist`（最小核心声明改动）**：仅在 `CFBundleLocalizations` 数组中新增 `de` 与 `ja`，使系统识别并加载对应本地化语言包；不修改任何系统权限文案键（`NSCameraUsageDescription`、`NSLocalNetworkUsageDescription`、`NSPhotoLibraryUsageDescription`、`NSPhotoLibraryAddUsageDescription`）、加密声明 `ITSAppUsesNonExemptEncryption`、`BGTaskSchedulerPermittedIdentifiers`、`UIBackgroundModes` 或 `apps/ios/PPass/PPass.entitlements`。
2. **`apps/ios/PPass/I18n/L.swift`（`en.lproj` 自动回退链）**：`L.s` 查表时先在当前解析语言子包中依次查询 `IOS` 与 `Localizable`；若未命中且当前子包不是英文子包，则继续在 `en.lproj` 中依次查询 `IOS` 与 `Localizable`；仅当 `en.lproj` 也未命中时才触发 `assertionFailure` 并返回键名。
3. **`apps/ios/PPass/I18n/AppLanguage.swift` 与语言选项文案**：新增 `.de` 与 `.ja` 枚举分支，补齐对应的 `labelKey`、`lprojName`（`"de"` / `"ja"`）、`appleLanguagesValue`（`["de"]` / `["ja"]`）、`resolvedLocale`、`resolvedPreferredLanguages`、`resolvedLanguageCode` 及 `AppLanguageStore.save` 持久化处理。`DiagText` 跨端诊断 JSON 维持现有 `zh` / `en` 映射。`language_de = "Deutsch"` 与 `language_ja = "日本語"` 直接写入各语言 `IOS.strings`（涵盖既有 `en.lproj`、`zh-Hans.lproj` 及新增 `de.lproj`、`ja.lproj`），做到零触碰 Android。
4. **全量补齐 `apps/ios/PPass/Resources/{de,ja}.lproj/` 四份资源文件**：
   - `InfoPlist.strings`：4 条；
   - `Localizable.strings`：250 条；
   - `Localizable.stringsdict`：7 条复数规则（德语含 `one` / `other`，日语含 `other`）；
   - `IOS.strings`：287 条（含新增 `language_de`、`language_ja`）；
   - 每语合计 548 条，与既有 `en.lproj`、`zh-Hans.lproj` 键集全量对齐。
5. **DEBUG 演示截图路由与单测门禁**：
   - `apps/ios/PPass/App/RootView.swift`、`apps/ios/PPass/Data/Fake/FakeBackend.swift` 与 `tools/ios/screenshots.sh` 仅在 DEBUG 演示模式下增加 `cleanup` 与 `buyout`（已解锁/无货币符号摘要态）截图路由，支持 `IOS_SHOT_LANG=de` / `ja` 自动化截图，不改变正式运行路径；
   - 同步更新 `UIResourceTests.swift`、`InfoPlistStringsTests.swift`、`AppBundleTests.swift` 与 `AppLanguageTests.swift`，覆盖四语键齐全、英文回退反证、跨语言零泄漏及后台续传锁屏隐私检查。

最坏失效：当后续迭代中某个新增键在非英文子包漏翻时，`L.s` 会自动回退至 `en.lproj` 返回可读英文原文，而非崩溃或显示裸 key，且 `UIResourceTests` 会在测试阶段直接拦截漏键；`apps/ios/PPass/Info.plist` 仅改动 `CFBundleLocalizations` 本地化数组，不影响加密声明 `ITSAppUsesNonExemptEncryption`、签名或系统权限配置。

## 明确不做

- 不改动 `apps/android/`、`apps/desktop/`、`crates/`、`assets/i18n/` 与 `tools/ios/gen-strings.py`；
- 不改动签名配置、`apps/ios/PPass/PPass.entitlements`、加密声明 `ITSAppUsesNonExemptEncryption` 与系统权限声明；
- 不变更 `DiagText` 跨端诊断 JSON 的 `zh` / `en` 映射范围。

## 备选方案（未采纳）

- **仅翻译核心路径子集**：只补齐高频主流程词条，二级页与次要提示暂保留英文。缺点是二级页会混显英文破坏界面一致性，且单测需要长期维护例外白名单，容易掩盖真实漏翻。
- **同步扩展 Android `values-de` / `values-ja`**：将 Android 资源与跨端字符串生成器一并纳入本卡。缺点是显著放大单卡改动面与跨端维护成本，偏离本次仅补齐 iOS 本地化并严控核心文件影响面的最小范围目标。

## 验收与反证

| 编号 | 验收条件与反证 |
| --- | --- |
| `INV-1` 全量词条齐全 | `en`/`zh-Hans`/`de`/`ja` 四语的 `InfoPlist.strings`、`IOS.strings`、`Localizable.strings`、`Localizable.stringsdict` 全键齐全，源码所有 `L.s`/`L.f`/`L.p` 字面键在四语均命中；反例：删任一词条时 `UIResourceTests` / `InfoPlistStringsTests` 失败。 |
| `INV-2` `L.swift` 英文回退兜底 | 非英文子包缺键时 `L.s` 自动回退 `en.lproj` 返回英文文案而非裸 key；反例：使用仅含子集键的测试语言包查询缺失键，返回英文原文。 |
| `INV-3` 跨语言零泄漏 | 在 `zh-Hans-CN` 系统偏好下应用内切 `.de` 时，文案、复数、日期、字节数、空间释放与解锁摘要均不得包含任何汉字（`[\u4e00-\u9fff]`）；切 `.ja` 时均按日语 locale 渲染，不残留简体中文独有字样；切 `.en` 既有断言保持全绿。 |
| `INV-4` 灵动岛锁屏隐私红线与零死词条 | `de`/`ja` 8 条后台续传文案均不含 `%@` 占位符且 `AppBundleTests` 四语校验通过；`tools/ios/gen-strings.py --check`、`tools/check-dead-i18n.py`、`tools/check-i18n-leaks.py` 全绿。 |
| `INV-5` DEBUG 演示截图路由 | `PPASS_ROUTE=cleanup` 与 `PPASS_ROUTE=buyout` 仅在 DEBUG 演示模式下生效，不改变正式运行路径；`buyout` 演示状态渲染不含具体货币符号的摘要与价值卡片。 |

## 交付顺序

本文件由 PR #1 单独合入 `origin/main`（`refs #2458`）。合入后，由实现 PR #2 引用主分支上的 `docs/decisions/2026-12-23-ios-de-ja-localization.md`，落地 iOS 代码、资源与测试并附 `INV-1` 至 `INV-5` 逐项验证证据以核销 `#2458`。
