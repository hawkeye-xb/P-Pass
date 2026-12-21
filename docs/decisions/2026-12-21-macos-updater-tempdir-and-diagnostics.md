# macOS 更新校验使用系统临时目录并记录失败阶段

- 状态：已采纳
- 日期：2026-12-21
- 采纳：产品负责人最初确认方案 1，纳入桌面 0.14.2（[原产品定案](https://github.com/hawkeye-xb/P-Pass/issues/2438#issuecomment-7900280799)）；2026-12-21 按第一性原理修订为方案 B（仅后端最小范围，关闭过度膨胀的 PR #2441），[产品定案修订（方案 B）](https://github.com/hawkeye-xb/P-Pass/issues/2438#issuecomment-7907223123)
- 关联：[#2438](https://github.com/hawkeye-xb/P-Pass/issues/2438)

## 背景

macOS 旧版进程可能继承启动会话的 `TMPDIR`。会话清理该目录后，进程仍保留原路径。Tauri 下载更新并完成 minisign 验签后，P-Pass 用 `tempfile` 创建发布者校验的解包目录。此时创建目录返回 `ENOENT`（os error 2），校验拒绝更新，应用替换尚未开始。原有桌面日志只记录通用的更新失败和服务恢复，缺少失败阶段、版本与脱敏底层错误。

在 macOS 26.2 arm64 上，使用官方 0.13.3-test.2 应用的隔离副本、Tauri Updater 2.14.1 和真实 0.14.1-test.1 更新包。在线检查及下载成功，包大小为 22,860,842 字节，minisign 校验通过。对同一份发布包和同一发布者校验实现，只修改隔离测试子进程的临时目录，得到以下对照结果。[复现记录](https://github.com/hawkeye-xb/P-Pass/issues/2438#issuecomment-7900243362)

| 对照 | 临时目录条件 | 发布者校验结果 |
| --- | --- | --- |
| 红 | `TMPDIR` 指向已删除目录 | `Rejected`，创建目录返回 `ENOENT`，探针退出码 42 |
| 绿 | `TMPDIR` 指向 macOS 分配的用户临时目录 | `Verified`，探针退出码 0 |
| 撤回再红 | `TMPDIR` 恢复为已删除目录 | 同样的 `Rejected` 和 `ENOENT`，探针退出码 42 |

使用可用的临时目录时，隔离副本的 Tauri 安装返回 `Ok(())`，磁盘版本升到 0.14.1-test.1，`codesign --verify --deep --strict` 通过。这组证据覆盖真实包的校验和隔离替换。修复版的自动化反证须在实现阶段验证。

## 决定

### 方案 B（修订采纳，后端最小范围）

严格按第一性原理收窄实施范围，只做后端两件事：

1. **`crates/platform/src/code_signature.rs`（macOS 发布者校验系统临时目录）**：macOS 发布者校验调用 POSIX `confstr(_CS_DARWIN_USER_TEMP_DIR)` 获取系统分配的用户临时目录，在该目录下原子创建 `0700` 私有随机子目录并在退出作用域时自动清理。系统目录不可查询或子目录不可创建时，fail-closed 明确拒绝安装。保留原有严格嵌套 codesign 与 Gatekeeper 语义校验（`CHECK_ALL_ARCHITECTURES | CHECK_NESTED_CODE | STRICT_VALIDATE`、团队 `DEVELOPER_TEAM_ID` 与 `DESKTOP_APP_ID`）以及对同一份已验签字节的防降级版本校验。Apple 安全编码指南推荐在 POSIX 层使用该接口获取用户临时目录。[Apple 安全编码指南](https://developer.apple.com/library/archive/documentation/Security/Conceptual/SecureCodingGuide/Articles/RaceConditions.html)
2. **`apps/desktop/src-tauri/src/update_install.rs` 与现有 `apps/desktop/src-tauri/src/service_state.rs` 日志入口（失败返回点脱敏诊断日志）**：在后端更新检查（`update_download` 内下载前的 `updater.check()` 清单复核与版本核对）、下载、校验、安装、重启（含现有壳重启入口 `apps/desktop/src-tauri/src/lib.rs` 中 `relaunch_shell` 的失败返回点，不改重启机制、不新增命令）的**失败返回点**，向现有本地 `desktop.log` 写入阶段、当前版本、已知目标版本（未知标 `unknown`）与脱敏底层错误。脱敏须去除私人路径、账号、凭据与 URL 敏感参数，并遵循单行与既有日志轮转上限。**边界说明**：前端 `apps/desktop/src/App.svelte` 直接经 updater 插件 `allow-check` 发起的初次检查失败不经过 `update_install.rs`，因方案 B 明确不改前端与 IPC/权限清单，该前端初次检查路径暂不在本后端日志覆盖范围内。
3. **保留既有更新链与服务启停契约**：Tauri Updater 继续负责下载、minisign 验签及应用替换，所有必需校验通过后才进入替换；现有服务暂停/恢复状态机保持不变，继续遵守「用户停过服务时不得被更新流程拉起」的硬规矩。

最坏情况是系统分配的用户临时目录也无法查询或创建。校验此时 fail-closed 拒绝替换，原 `.app` 保持完整，`desktop.log` 记录脱敏的校验失败阶段与原因，用户可使用同通道官方 DMG 手动覆盖恢复更新。

### 明确不做（非目标，防范围膨胀）

- 不改前端界面、不改 `apps/desktop/src/App.svelte` / `apps/desktop/src/lib/updateFlow.js` / 双语文案；
- 不改 `apps/desktop/src-tauri/capabilities/default.json`、不新增 Tauri IPC 命令；
- 不做跨进程重启成功回执或落盘对账状态机；
- 不改现有服务暂停/恢复状态机与 Windows NSIS 安装器归因逻辑。

### 备选方案（未采纳）

在启动时清理或重设继承的 `TMPDIR`。这个做法会改变整个应用和子进程的临时目录行为，并要求所有启动入口都应用同一规则。最坏情况是某个入口仍传入失效的会话目录，或重设变量影响其他组件，导致更新再次失败。方案 B 将修正精准限制在发布者校验使用的解包目录。

## 验收与反证

| 不变量 | 验收条件及反证 |
| --- | --- |
| INV-1 复现基线 | 用隔离的官方旧包（`0.13.3-test.2` 副本）尝试升到 `0.14.1-test.1`，记录首次失败阶段、脱敏底层错误和应用包替换前后的实测版本。失败未发生替换时，实测版本应保持一致，保留现用安装与用户数据。 |
| INV-2 后端失败阶段日志与脱敏 | 分别在后端检查（`update_download` 内 `updater.check()` 复核）、下载、校验、安装、重启的**失败返回点**触发受控失败，核对现有 `desktop.log` 记录的阶段、当前版本、已知目标版本（未知时标 `unknown`）及脱敏底层错误（并如实声明：前端 `apps/desktop/src/App.svelte` 直调 updater 插件 `allow-check` 的初次检查失败不属本后端覆盖范围）。反证：去掉失败日志写入，或在错误中注入完整私人路径、账号、凭据或带敏感参数的 URL 时，若缺失阶段/版本或泄露出未脱敏敏感信息，对应测试须失败。 |
| INV-3 系统临时目录修复与验签 | 独立子进程以已删除目录作为 `TMPDIR`，使用真实签名包完成「修复前红（`ENOENT`）→ 修复后绿（通过 `confstr(_CS_DARWIN_USER_TEMP_DIR)` 原子创建 `0700` 私有随机子目录并在退出时自动清理，校验通过）→ 撤回修复再红（回到原 `tempfile` 默认目录再次 `ENOENT`）」对照验证。对同一份已验签字节保留原有严格嵌套 codesign 与 Gatekeeper 校验及防降级版本校验；系统目录不可查询/不可创建、签名不符或旧包版本时，必须 fail-closed 拒绝安装且原 bundle 完整。撤掉校验失败阻断或目录权限/清理校验时，回归测试须失败。 |
| INV-4 受影响版本、手动恢复与服务启停保护 | 用提交和发布包证据核实最早受影响版本及旧版自更新触发条件，并在隔离环境验证同通道官方 DMG 手动覆盖恢复路径（核对前后版本、原有配置与用户数据）。验证既有服务启停保护不被破坏：更新或重启失败时不得吞掉失败日志，且用户原先停用的服务必须保持停用（不改动现有服务暂停/恢复状态机）。把失败日志吞掉或让更新流程拉起已停服务时，回归测试须失败。 |

实现 PR 须按 #2438 的 INV-1 到 INV-4 原编号逐项给出后端测试和实测证据，包含官方旧包复现基线、真包红 → 绿 → 撤回再红对照、五阶段失败脱敏日志反证、官方 DMG 手动恢复验证与不拉起已停服务反证。自动化测试通过真实校验、日志输出或后端命令结果判断行为，不涉前端界面、权限清单改动或跨进程重启回执。真实签名包及运行版本验证在隔离环境完成。

## 兼容与交付

缺陷由 `db0a557e` 引入。仓库最早包含该实现的正式发布标签为 `v2026.10.6`（macOS 0.10.0），现有公开发布包可追溯到 `v2026.10.7`（macOS 0.10.1）。触发条件是旧版应用仍在使用已经失效的 `TMPDIR`。受影响用户可完全退出 P-Pass，从 Finder 重新打开，再检查更新。如果仍失败，可退出应用并用同一发布通道的官方 DMG 覆盖应用，保留照片库和配置。

方案纳入桌面 0.14.2。桌面 0.14.1 对应的 `v2026.12.5` Release workflow 已从 `f38898775f` 触发。本收窄修订文档经独立只读评审合入 `origin/main` 后，随后提交仅包含上述后端最小范围的核心实现与回归测试 PR，并引用主分支上的本采纳记录。
