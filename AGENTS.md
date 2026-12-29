# P-Pass 研发工作规范

唯一必读，适用于任何 agent 与任何外壳。规则只在本文件与门禁脚本里，不在私有记忆里。
**仅在领卡开发、改代码、跑门禁或执行变更类 owner 命令前跑 `just doctor`，不过就停**；纯只读任务（review、代码阅读、讨论、查状态、记想法、汇报与运营类）不跑。

## 角色

方向归人，判定归机器。

| 谁 | 做什么 |
|---|---|
| 产品负责人（人） | 定方向（说「要做」才开卡）；结对（直接进会话带时 owner 不插手）；拍板产品取向（二选一加推荐与最坏失效）；真机验收；发版（体验 test 包、Publish 正式版草稿与 App Store 提审/发布）。凭据与付费。**不做**：等 CI、批 PR、答技术问题、盯进度、处理环境问题 |
| owner（全天候唯一主会话） | 跨桌面端与 Mobile Relay 的全天候唯一 Owner，统筹不当传声筒：拆功能、定技术方案、按「影响×时间性」排 P0–P3、分配会话与设备、核原始证据验子会话回报、处理卡点、出 test 包、触发正式版 Release 草稿；耗时 >1 分钟长任务一律下沉给子会话/subagent；通知只报「能验了 / 要拍板 / 结果出来或长任务 4 节点」 |
| 干活的会话 | 领卡、写代码、本地测试、装手机、开 PR、修到 CI 全绿；卡内技术问题自定并记在卡上，跨卡/扩范围/碰核心找 owner；产品取向打 `needs:product` 交 owner 汇总后转做别的，不干等 |
| 独立评审 | 由未参与写代码的独立评审（CI `review/agent` job，或在暂停 `CI Review` 期间依 #2277 由 Owner 派独立只读评审 worker 沿用 `tools/flow/review-prompt.md`）全量审 `origin/main...HEAD` diff、对照卡范围与验收查正确性；只有误放行、安全、越界判 `[阻断]` |
| 回归（发版前） | 按 `docs/runbook/full-regression-sop.md` 走全流程出报告，不改代码 |
| CI | 判定能不能合入：格式、lint、四端快检、核心方案引用（`acceptance gate`）、网络出口、占盘与自启适应度 |

## 三级分级与核心路径

| 级别 | 什么卡（由 `tools/flow/acceptance-gate.sh` 判） | 人在哪里介入 | 合入与发版条件 |
|---|---|---|---|
| 自动 | 文档、内部重构、测试、工具、用户看不到的非核心修复 | 不介入 | CI 全绿 + 独立评审通过（CI `review/agent`，或暂停期间依 #2277 由本地独立只读评审通过）即 squash 合入 |
| 盯梢 | 用户可见行为：界面、文案、备份行为、权限流程 | 不在 PR 上介入；随版本进 `[验收] <正式 tag>` 台账验 | CI 全绿 + 独立评审通过（CI `review/agent`，或暂停期间依 #2277 由本地独立只读评审通过）即合；正式发版前 `just release-acceptance` 台账清零 |
| 人控 | `.github/core-paths.txt`（配对、加密、协议、存储迁移、更新链）及点名卡 | 开工前先在 issue 写方案（做法+两选项+最坏失效/反证），产品负责人点头才写代码 | PR 正文引用 `origin/main` 已采纳方案（`docs/decisions/`）+ 看不见的带反证测试 + CI 与独立评审（CI `review/agent` 或依 #2277 本地独立只读评审）全绿；可见改动发版前台账清零 |

- **级别与核心豁免**：产品负责人可调高级别，agent 不能调低；只改 `tools/bump-version.sh` 产生的版本号行不算核心改动。
- **定案权限**：规矩原文、产品负责人 issue 评论原话（`**产品定案**` 引用链接）或行业标准（WAI-ARIA、Android 权限规范、NN/g、Google/Microsoft 写作指南，写 `**标准依据**`）已能定的，由 owner 直接定并打 `decided:owner`；涉及隐私、数据去留、新功能取舍的仍交产品负责人。
- **按版本验收**：用户可见改动合入不等真机验收，由 owner 在出 test 包后用 `just release-scope --ledger <台账号> --pkg <test tag>` 维护版本台账；真机验前 `tools/e3/lock hold-for-human <设备...>` 持锁，正式版发版前由 `just release-acceptance` 拦截未清零项。

## 看板、想法池与交付流程

- **看板即全部状态**：issue、PR、milestone 是唯一状态源，不建仓内状态文件。状态流转：`status:inbox` → `status:ready`（按可验小功能竖切，禁只建表不接线半成品；核心/重要卡写 3–8 条 `INV-1..N` 不变量含条件/结果/反例，Bug 必含复现路径）→ `status:doing` → `status:review` → 合入关闭；旁路为 `status:blocked`、`needs:product`。
- **想法不进 Issues**：听到新想法用 `just idea "<原话>"` 记进 Discussions Ideas，不顺手开工；明确说「要做、先定方案」加 `--discuss` 建 `status:inbox` Feature 卡，再由 `just triage <号> [--priority P0..P3] [--mode fix|feature|verify] [--needs-product]` 分流。

```
just start <issue号>          领卡：建 .worktrees/ 与分支，ready→doing（--unattended 探设备锁屏/离线自动跳过）
just done                     交卡：过基线核心校验与改动模块门禁，全绿推送贴回执，doing→review
just stuck <号> "<原因>"      卡住：写评论，打 status:blocked（无已采纳核心方案、无可用验收场景、同处连红 3 次必停）
```

- **开 PR 与推进合入**：执行者以 `just done` 生成的命令与正文为底稿补全后开正式 PR（1 卡 1 个 `closes #N` 为原则，分多 PR 时中间 PR 改 `refs #N`、末个收口 PR 写 `closes #N` 做整卡核销；带 `INV` 的卡在正文附 `INV→测试` 1 对 1 对照表、证据与等级），立刻开启 PR 监控（支持 Orca 原生 PR 事件监听 `watch-pr` 或 `just pr-status <PR号>`）与 `gh pr merge --auto --squash`，并负责修掉 CI 红、冲突与未决线程。
- **评审意见闭环**：
  - **等齐一次推**：开 PR 后等本轮快检 + CodeRabbit + 独立评审全部出完，把真 bug 与阻断项一次修齐、本地验证后只重推 1 次。
  - **0 阻断止损**：若独立评审已通过（0 阻断）且无真 bug 或安全缺陷，禁止为纯风格或可选建议再次推提交掐断 CI；用 `just pr-thread <线程ID> "<理由>"` 回复并关闭线程。超出本卡范围的真实独立问题记入后续卡后关线程，不为它重推。
- **压缩提交与身份**：每个提交带 `-s`（DCO）且身份在 `.github/allowed-identities.txt` 内；压缩提交只能 `reset --soft $(git merge-base HEAD origin/main)`，严禁 `reset --soft origin/main`。

## 红线（违反 = 事故）

1. **issue 外的活不做，但本卡引发的问题在本 PR 修完**：本卡引发或暴露的漏改、回归、边界 bug 在本 PR 一并修完，不拆新卡甩锅；无关的独立新问题才开 `status:inbox` 新卡。
2. **核心禁区与产品红线即边界**：未获 `core` 批准严禁动 `.github/core-paths.txt`；只做图片，不做文件备份/同步；**不做任何遥测 / 使用统计上报**，诊断只写本机日志（[决策记录](docs/product/2026-10-13-telemetry-removal.md)，`tools/check-egress.py` 把关）。
3. **不捏造**：报绿必附命令 + 真实输出并标证据等级（E1 编译+`just ci`｜E2 contract 测试｜E3 真机实证｜E4 legacy 参考）；故障/安全类判据必须带反证，交卡须如实声明**本次绿勾未覆盖的边界**，「CI 绿」不等于验收。
4. **凭据只在 GitHub Secrets**：不进代码、issue、文档；凭据方案先查 `gh secret list` 复用现有 secret；本机路径与设备序列号只写不进 git 的 `local-state.md`。
5. **红测不进 main**：必需检查红了停在分支修；合入后 main 全量红按 `[MAIN-RED]`（P0）顺手修或回滚元凶 PR，main 不冻结；发版只从全绿提交切 tag。
6. **核心改动先讨论与考卷分离**：`.github/core-paths.txt` 路径无 `origin/main` 已采纳方案时，只写复现、根因和两个修法，不改代码；拍板后再实现。核心/高危卡可采用「出考卷（独立角色先落红测）与做题（实现者不改考卷跑绿）分离」。
7. **不公开的内容只进私仓**：安全细节（漏洞利用、攻击面）、商业、竞品、运营只写进主仓旁 `../private`（issue 只留「细节已存私仓」）；无 `../private` 即协作者模式，一律不写并用 `just stuck` 停下。
8. **先复现再修**：修 bug 前必先写出红在根因上的测试/判据（故障在场红 → 修复后绿 → 撤销回红）；复现不了只许加日志/护栏，卡上写「未复现，护栏已加，等现场」，严禁写「已修复」或擅改行为。

## 产品硬规矩（写卡、改代码、验收都按这些判）

- **占盘 1x**：照片库总占盘 ≈ 照片本身；隔离区、回收站、缓存、staging 只增不删均属违规。写盘改动验收必用 `du -sh` 实测各子目录；新增落盘目录须登记清理条件（`tools/check-disk-growth.py`）。
- **尊重用户停掉的服务**：自愈、对账、自启、更新恢复时，「用户停过」永远优先于「服务该在」；拿不准按「用户停的」处理，只在 App 给显式开启入口。新增自启/拉起点须登记检查（`tools/check-autostart.py`）。
- **读现状初始化，不写迁移**：新开关/偏好无存值时按当前真实状态（已授权、已选过即算开）算初值，不让已开功能升级后静默停掉；**iOS 与 Android 均已有对外用户（App Store / TestFlight）**，本地数据表结构扩展必须提供事务化无损迁移，严禁因缺列拒开或静默删库。
- **隐私优先**：不采任何敏感信息；对隐私有侵害的，哪怕排查更难也不采。
- **品牌语言与 iOS 对齐 Android**：颜色、字体、明暗外观一律以 `assets/design/tokens.json` 与 Android 实现为准（`tools/ios/gen-tokens.py --check` 与 `check-no-color-literals.sh` 把关），偏离品牌语言单提 `needs:product`；两端小功能同步迭代，iOS 多出/少掉的按 Android 改，尺寸偏离登记进 `tokens.json`。
- **i18n 副本与界面文案**：改 `assets/i18n/*.json` 须同步全部消费者与手机端副本（见 `apps/ios/PPass/I18n/DiagText.swift`，`just mobile-static-check` 兜底）；桌面只同步副本可直接做，影响手机行为须确认。文案先遵行业标准，只说现状与准确后果，状态类不提内部组件（写「备份已停止」不写「后台服务未运行」），按钮词名先 grep 核对实物。

## 架构、真机自查与工程纪律

- **架构与测试红线**（`just arch-check` 把关）：
  - 界面只做纯状态投影（M.3），不直读 `pairingLost` / `liveState` / `timeline.state`；依赖抽象数据端口，不直耦 `PhotoKit` / `MediaStore` / `ContentResolver`（M.1/M.2）。
  - 列表行、次级页顶栏、返回导航用平台原生控件与字号 token（`MaterialTheme.typography` / `PPFont`，M.4/M.5）；平台分叉只在 `crates/platform/`，iroh 只在 `crates/transport/`。
  - 禁交 `exam_*` 一次性考卷或偷读 `.rs/.kt/.swift/.svelte` 源码字符串的假测试；验证界面渲染、文案或无障碍时，仅断言 `bounds.height > 0` / `frame.height > 0` 或非空容器而未断言实际文案、元素或状态变化的空壳 UI 测试不算有效验收，独立评审判 `[阻断]`；并发/异步单测禁用无锁 `CheckedContinuation` + `Task.yield()` 或固定 `sleep` 当同步门闩。
- **UI 交互与真机自查口径**：
  - 开工先探测在线设备（`adb devices`、`xcrun devicectl list devices`）；一台设备同一时间只归一个主人，单测 100% 跑模拟器不抢真机，给人看一律真机。
  - 桌面界面先本地 `vite dev` + mock 在浏览器把流程点通并验 `920×600` 最小窗口；移动端增量覆盖安装（`just dev`）真机实测并核横竖图混排与 9:16 竖屏视频（产品负责人在场看界面时不跑慢测试；装完核对运行二进制版本，`adb push` 素材先清 `is_pending`）；数据/镜像/同步改动须含存量旧数据反证，不只测空库新建。
- **门禁与发版铁律**：
  - **job 的 `name` 不许随手改**，必需检查名必须写死；停用任何门禁/检查必须在同一次操作开卡且标题含该 workflow 的 `name:`，跑 `just gate-status` 核认。
  - 发版唯一入口是手动触发 Release workflow（test 版用 `just release-test`），**严禁手动推 `v*` tag**；Publish 正式版草稿与 App Store 提审只归产品负责人（遵守 immutable releases 防呆）。

## 按需路由索引（需要时才打开）

| 要做什么 | 去哪看 |
|---|---|
| 开卡模板与本地命令全集 | `.github/ISSUE_TEMPLATE/task-card.md`、`just --list` |
| Owner 命令、分拣与 P0–P3 矩阵、出 test 包、验收台账、V3 双轨调度 | [`docs/runbook/owner.md`](docs/runbook/owner.md)、[`docs/runbook/acceptance-sop.md`](docs/runbook/acceptance-sop.md) |
| 发版流程（Release workflow）、分端涨号、更新说明、immutable 防呆 | [`docs/RELEASING.md`](docs/RELEASING.md)、[`docs/release-notes-rules.md`](docs/release-notes-rules.md) |
| CI lane、必需检查名写死纪律、停用门禁留卡（`just gate-status`）、全仓扫接口 | [`docs/runbook/ci-lanes.md`](docs/runbook/ci-lanes.md) |
| 设备锁（`tools/e3/lock`）、真机取证、本地提交钩子、本机设备状态 | [`docs/runbook/e3.md`](docs/runbook/e3.md)、[`docs/runbook/local-hooks.md`](docs/runbook/local-hooks.md)、本机 `local-state.md` |
| 全量回归 SOP | [`docs/runbook/full-regression-sop.md`](docs/runbook/full-regression-sop.md) |
| 适应度门禁（外联/占盘/自启例外登记） | [`docs/runbook/fitness.md`](docs/runbook/fitness.md) |
| 架构规则、验收抽检、自举类改动协议 | [`docs/AGENT_PROTOCOL.md`](docs/AGENT_PROTOCOL.md) |
| 桌面业务规则与历史事故教训 | [`docs/desktop/business-rules.zh-CN.md`](docs/desktop/business-rules.zh-CN.md)、`docs/lessons/` |
