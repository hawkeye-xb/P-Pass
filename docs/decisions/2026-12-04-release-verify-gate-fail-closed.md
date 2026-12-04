# Release 发版前验证门禁改为严格白名单 fail-closed，且 TestFlight 不得绕过草稿门禁

- 状态：已采纳
- 日期：2026-12-04
- 采纳：产品负责人 2026-12-04 拍板采纳方案 A（严格白名单 fail-closed + TestFlight 纳入 create-draft 总闸）
- 关联：#2288（run 47194592484 事故与修复）、#1187（发版前全量验证）、#1349（发版唯一入口）、#1546（test-channel 收敛）

## 结论

将 `.github/workflows/release.yml` 中 `create-draft`、`ios`（TestFlight）与 `cleanup-test-channel` 的上游结果判定全部从**黑名单排除**（`!contains(needs.*.result, 'failure') && !contains(needs.*.result, 'cancelled')` 与 `!= 'failure'`）改为**逐项显式白名单 fail-closed**；同时将 `ios` 与 `finalize-ios` 显式挂在 `create-draft` 之后，彻底封堵「验证门禁 `abandoned` 穿透放行」与「草稿失败时 TestFlight 抢跑上传」两类发布事故，并配齐基于真实表达式求值器的自动化回归测试与变异反证门禁。

## 背景

1. **run `47194592484` 事故（#2288，2026-12-03，`v0.13.1-test.2`）**：
   - `发版前验证 · iOS` 内的 `ios-ffi`（`144569884378`）与 `ios-packages`（`144569884477`）排队 15 分钟未分配到 runner，REST API 显示 `cancelled`（0 步执行），但 GitHub Actions 在 `needs` 上下文中记录其结果为 **`abandoned`**（`CI iOS gate` 日志原样输出 `"result": "abandoned"` 并使 `CI iOS gate` 于 `20:35:16Z` 以 `failure` 退出）。
   - 然而 `release.yml` 的 `create-draft` 与 `ios` 均采用黑名单判断：
     `!cancelled() && needs.plan-builds.result == 'success' && !contains(needs.*.result, 'failure') && !contains(needs.*.result, 'cancelled')`。
   - 当可复用 workflow `verify-ios` 内含 `abandoned` 子 job 时，caller 侧聚合状态不是 `'failure'` 也不是 `'cancelled'`，导致黑名单条件求值为 `true`：`create-draft`（`20:47:01Z`）与 `iOS (TestFlight)`（`20:47:02Z`）在 `verify-rust` 结束后照常执行并完成发包与 `test-channel` 指针切换。
   - 历史对照 run `46681660780`（2026-12-01）证实：当 `ios-packages` 正常失败（`failure`）时，`needs.verify-ios.result == 'failure'` 会被拦住；只有遇到 `abandoned` 等非黑名单状态时才发生 fail-open 穿透。
2. **TestFlight 绕过 `create-draft` 抢跑（历史对照 run `42778561799`，2026-11-10）**：
   - 现有 `ios` job 未依赖 `create-draft`，`finalize-ios` 也只依赖 `ios`。当 `create-draft` 因版本门禁或 tag 校验失败时，`iOS (TestFlight)` 仍并发运行并成功上传 TestFlight。
3. **收敛作业同类黑名单隐患**：
   - `cleanup-test-channel` 对四个 writer 使用 `!= 'failure'`，若 writer 为 `cancelled` 或 `abandoned` 会误触发清理。
4. `.github/workflows/release.yml` 与 `tools/release/**` 命中 `.github/core-paths.txt`（核心更新链），按 `AGENTS.md` 红线 6 须先采纳本方案再合入实现 PR。

## 决定

### 1. `.github/workflows/release.yml`：严格白名单 fail-closed 闭环

- **`create-draft`**：保持 `needs: [plan-builds, verify-rust, verify-docs, verify-e2e, verify-desktop, verify-android, verify-ios]`，删除 `!contains(needs.*.result, ...)`，改为逐项显式白名单：
  - `needs.plan-builds.result == 'success'`；
  - 每次发版必跑三项（`verify-rust` / `verify-docs` / `verify-e2e`）：
    `(needs.<v>.result == 'success' || (!inputs.release && needs.<v>.result == 'skipped'))`（`inputs.release=true` 时严禁 `skipped`）；
  - 按需平台三项（`verify-desktop` / `verify-android` / `verify-ios`）：
    仅在 `success`，或「`skipped` 且（`!inputs.release` 或对应端 `plan-builds.outputs.* != 'build'`）」时放行（`verify-desktop` 要求 `macos != 'build' && windows != 'build'`）。
  - 任何 `failure` / `cancelled` / `abandoned` / `timed_out` / 空值 / 未知值一律阻断。
- **`ios`（`iOS (TestFlight)`）**：
  - `needs` 增加 `create-draft`（变为 `[plan-builds, create-draft, verify-rust, verify-docs, verify-e2e, verify-desktop, verify-android, verify-ios]`）；
  - `if` 同时要求 `needs.create-draft.result == 'success'` 与上述 6 项 `verify-*` 显式白名单（再叠加原有平台与 `outputs.ios == 'build'` 过滤）。
- **`finalize-ios`**：
  - `needs` 改为 `[create-draft, ios]`，`if` 增加 `needs.create-draft.result == 'success'`，确保所有上传/清单/基线/正文/收敛下游 job 均以 `create-draft == 'success'` 为唯一总闸。
- **`cleanup-test-channel`**：
  - 四个 writer（`upload-android` / `finalize-manifest` / `finalize-manifest-windows` / `finalize-ios`）的 `!= 'failure'` 全部改为 `(result == 'success' || result == 'skipped')`。

### 2. 自动化回归测试与变异反证

- **新增 `tools/release/test-verify-gate.py`（带 `--self-test`）**：
  - 直接加载真实 `.github/workflows/release.yml`，复用 `tools/release/gha_sim.py` 的表达式引擎做全真值表求值与结构/反模式检查：
    1. 禁止全文件出现 `contains(needs.*.result, ...)` 或 `!= 'failure'`/`!= 'cancelled'` 黑名单；
    2. 校验 `create-draft` 与 `ios` 在 `release=true/false`、全构建/部分端 `reuse`/`skip` 下的全部状态组合（含 `abandoned`、`cancelled`、`failure`、`timed_out`、`unknown`、`''`、`None`、`skipped`）；
    3. 校验 `ios` 及全部下游发布 job 在 `create-draft` 非 `success` 时一律阻断；校验 `cleanup-test-channel` 对 writer 的 `cancelled`/`abandoned` 阻断；
    4. 内置 9 项变异反证（退回黑名单、移除 `create-draft` 依赖、漏掉 `verify-ios`、放宽必跑项/构建项允许 `skipped`、下游绕过 `create-draft`、收敛退回 `!= 'failure'`），每项变异必须判红。
- **接入 `tools/release/dry_run.py`**：
  - `build_result()` 按真实 `needs` 求值 `ios`；`test_per_end()` 为 `finalize-ios` 传入 `create-draft`；
  - `verify_gate()` 覆盖全部 6 个 `verify-*`（含 `verify-ios=abandoned` 与 `verify-desktop=cancelled`），断言 `create-draft`、`ios` 与全部下游均跳过且无 Release/tag 产出。
- **双处门禁挂载**：
  - `.github/workflows/ci-docs.yml` 的 `release-plan` job 增跑 `python3 tools/release/test-verify-gate.py --self-test`；
  - `tools/just/checks.just` 新增 `release-verify-gate-test` 并纳入 `flow-tests`。

## 理由

- **本质保证**：发版门禁属于安全关键控制点，任何未知、异常或被平台降级的上游状态（如 `abandoned`）都必须默认拒绝（fail-closed），绝不能「没见到 `failure`/`cancelled` 就放行」。
- **业界标准**：安全与发布流水线门禁普遍遵循默认拒绝（allowlist / fail-closed）与单点收敛原则。仓库内的 `tools/ci-gate.sh` 自身已采用 `success | skipped ⇒ OK，其余一律失败` 的白名单语义；本次改动使 `release.yml` 与之完全对齐，并进一步收紧「应跑的 `verify-*` 不得被 `skipped` 绕过」。
- **单点总闸**：`create-draft` 仅耗时约 12 秒，将 `ios`（TestFlight）挂在其后不增加可感知耗时，却消除了「草稿或版本门禁失败后仍向 TestFlight 发出孤立构建」的长期缺陷。

## 后果

- **正面**：
  - 彻底杜绝可复用验证 workflow 任一子 job 失败、取消或排队超时（`abandoned`）后继续建 tag、建草稿、上传资产、上传 TestFlight 或移动 `test-channel` 指针的事故；
  - 彻底杜绝 `create-draft` 失败时 TestFlight 抢跑上传；
  - 任何未来对 `release.yml` 门禁的误放宽都会在本地 `just flow-tests` 与 PR `CI Docs` 阶段立即判红。
- **代价与兼容**：
  - `ios (TestFlight)` 需多等待约 12 秒（`create-draft` 执行时间），相对其约 25 分钟的构建与上传耗时可忽略；
  - 若未来在 `release.yml` 新增新的 `verify-*` job，须同步加入 `create-draft`、`ios` 的白名单与 `test-verify-gate.py` 列表；
  - 仅修改 `release.yml`、测试脚本与文档（`core-hidden`），不影响正式版 `v2026.12.2` 的 `plan-builds.sh` 构建/复用判定，也不新增或失效台账 `#2289` 的任何验收项。

## 备选

- **备选方案 B：保留 `!contains(needs.*.result, ...)` 并补加 `&& !contains(needs.*.result, 'abandoned')`**：不采纳。黑名单模式天然 fail-open，无法抵御 `timed_out`、空值、未来新增状态或必跑项意外 `skipped`，且无法修复 `iOS (TestFlight)` 绕过 `create-draft` 抢跑的问题。
- **备选方案 C：为每个可复用 CI workflow 新增 `workflow_call.outputs` 显式回传状态字符串**：不采纳。改动面波及 6 个 CI workflow，且当可复用 workflow 自身在 runner 分配前被平台 `abandoned` 时，其 `outputs` 同样为空；在 `release.yml` 侧对 `needs.<verify>.result` 做严格白名单已足够且更简单可靠。
