# P-Pass — Claude Code 专属说明

本仓库的执行规范是**模型无关**的，只有一份，在根目录
[`AGENTS.md`](AGENTS.md)——不管你是 Claude Code、Kimi 还是别的 agent，先读它。

本文件只放 Claude Code 这个工具本身特有、其他 agent 用不到的内容。不要在这里
重复 `AGENTS.md` 已写的规矩，改一处即可，改两处必然漂移。

## 按需分配模型

主会话每次调用工具都带着整段上下文计费；机械活不需要强模型，也不需要这么长的历史（路由定义见 `~/.agents/GLOBAL.md`）：

- **主会话（`opus`）**：路由 `claude-opus-5-5-route13`（`gemini-4-neon`），只做意图对齐、拆卡统筹、方案把控、消化子任务结果与汇报；长任务一律下沉。
- **深度思考 Advisor（`fable`）**：路由 `claude-opus-5-5-route12`（`gemini-4-carbon`，`high`），复杂架构拍板、疑难根因排查或连续卡住需第二意见时，派生只读 `Agent(model: "fable")` 独立审视，由主会话吸收后汇报。
- **后台开发子会话 / Subagent（`sonnet` / 默认子 agent）**：路由 `claude-opus-5-5-route05`（`chatgpt/gpt-6.2-sol`，`high`），承接独立卡开发、常规修复与验证；结果由主会话消化后汇报，干活子会话严禁再调 `start_session` 生孙会话。
- **便宜三方主力（`haiku` / 机械与批量活）**：`Agent(model: "haiku")` 已路由 `claude-sonnet-5-route02`（`deepseek-v4.1-flash-1017`），或经 `~/.local/bin/claude -p --model deepseek-v4.1-flash-1017` 外包代码库调研、补单测、机械重构、日志检索、哈希对账、按 SOP 跑回归等任务。
- **先把脚本写对再跑**：失败一次就停下来想清楚，不要边跑边改、来回试。
- 长流程（如全量回归）开始前就按上面拆好，不要跑到一半才拆。

## 单 Owner 统筹与子会话结对同步

- 本仓在 Claude Desktop 下只保留 **1 个日间 Owner 主会话**统筹排程、分支与设备锁，并行任务通过 `start_session` 子会话或 `Agent` 承接，不另起平行顶层会话抢资源。
- **用户结对与状态同步**：产品负责人可能直接点开侧边栏/分屏里的某个子会话结对讨论或拍板，其结论不会自动推回主会话；Owner 接管后续调度前先通过 `list_events` / issue 回执核对子会话最新状态或向产品负责人确认，避免覆盖刚定下的方向。

## 开 PR 后立即打开 PR 监控（Claude Desktop，产品负责人 2026-11-05 定）

`AGENTS.md`「交付流程」要求开 PR 的会话把它推进到合入。在 Claude Desktop 里由 app 的 PR 监控唤醒会话：

- **确保在卡 worktree 内单独开 PR**：若子会话经 `start_session(use_worktree: true)` 启动、已在专属 worktree 中，直接在当前目录切出卡分支即可；若从主仓跑 `just start <号>` 建了 `.worktrees/<号>-<slug>`，先用 `EnterWorktree(path=<卡目录>)` 把会话切进该 worktree。随后照 `just done` 末尾单独一行打印的 `gh pr create …` 用 Bash 工具**直接**单独运行（不包进脚本、不放后台、不拼 `cd <卡目录> && gh pr create`），app 才把这个 PR 记为本会话所开；`just done` 自己不开 PR。
- 运行后立刻调 `set_monitor`，`auto_fix`、`address_comments`、`auto_archive_on_close` 三项全开（先 `get_status`，
  没报出这个 PR 就 `bind_pr`）。app 没有全局默认开关，每个 PR 都要开。
- 只有本会话在对应 worktree 里直接运行 `gh pr create` 开的 PR 能由会话打开 `auto_fix`；事后按分支绑上的开不了，
  把报错原文报给 owner，不换花样重试。
- 打开后不轮询 CI（不用 `/loop`、定时任务或反复 `gh pr checks`），等 CI 红、新评审意见、冲突把会话唤醒再处理。
- **多 PR 后台兜底**：子会话单 PR 优先按本节打开 Claude Desktop 原生 `set_monitor`；若 Owner 主会话需同时盯多个未绑定到自身的在途 PR，可在后台挂 1 个仓库级 `just pr-watch --state-file <路径>`（等待期 0 token，状态跃迁或合入时唤醒），不用 `/loop` 或定时轮询。

## 权限申请由 owner 汇总（产品负责人 2026-11-16 定）

- 子会话、sub-agent、A2A 不得各自直接向产品负责人发起权限申请或连续弹窗。
- 确需新权限时，先向 owner 主会话报告所需命令/权限、原因以及不给时的替代方案，由 owner 合并后统一询问产品负责人；
  得到同意后再由对应执行者发起。
- 被用户或外壳拒绝的权限，不得由 owner 或其他会话绕过代执行。

## 已放行命令的写法（Claude Desktop，产品负责人 2026-11-05 定）

放行规则按命令开头逐字匹配，写法不对就弹窗打断人。照下面写，不试错：

- 自动合入：`gh pr merge --auto --squash <号> --repo <owner>/<repo>`（参数顺序固定，`just done` 打印的就是这一行）。
- 处理评审线程：`just pr-thread <线程ID> "<理由>"`；查 PR 卡点：`just pr-status <号>`。
- 记想法：`just idea "<原话>"`，原话必须是第一个参数，要先定方案再加 `--discuss`：`just idea "<原话>" --discuss`。
- 领卡、交卡、停下：`just start …`、`just done …`、`just stuck <号> "<原因>"`。
- **放行的命令一律单独执行**：不在前面接 `cd … &&`，不放进管道或 `;` / `&&` 复合命令的开头。要换目录，先单独 `cd <目录>`
  （会话目录内的 `cd` 会保留到下一次调用），再单独运行命令。

## 长命令与后台任务

- 默认跑在前台，等它结束再汇报。只有预计超过前台上限（约 10 分钟）时才放后台。
- 放后台后汇报「在等」时，附上正在跑的进程 pid 和日志路径（`pgrep -fl <命令>` 核实还活着）；进程已经不在就不说「在等」，
  先看日志结尾判断它是跑完了还是挂了。

## 设备锁

- 规则与命令在 `docs/runbook/e3.md`「设备锁」（构建在锁外、本机桌面 App 算 mac 设备、人工验收前 `hold-for-human`）。
  Claude Desktop 这边要注意的：手动操作设备时用 `tools/e3/lock <设备> <命令…>` 套住那一条命令，不要另起一个长驻后台进程占着锁；
  会话结束或转去做别的事之前跑 `tools/e3/lock status`，确认自己没留下占用。
- `hold-for-human` 的持锁进程只靠 nohup 挡挂断信号，外壳中断整个进程组时锁会被放掉：发 SOP 前和判定前各跑一次
  `tools/e3/lock status`，确认仍是「人工验收中」。
